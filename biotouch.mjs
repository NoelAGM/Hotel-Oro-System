const namespace = "urn:schemas-microsoft-com:office:spreadsheet";
const problem = message => { throw new Error(message); };
export const clockId = value => /^\d{1,8}$/.test(String(value).trim()) ? String(Number(value)) : "";

const children = (node, name) => [...node.children].filter(child =>
  child.namespaceURI === namespace && child.localName === name);
function cells(row) {
  const values = [];
  let index = 0;
  for (const cell of children(row, "Cell")) {
    const explicit = cell.getAttributeNS(namespace, "Index");
    if (explicit) index = Number(explicit) - 1;
    if (!Number.isInteger(index) || index < 0 || index > 80) problem("Invalid time card column.");
    values[index] = children(cell, "Data")[0]?.textContent.trim() || "";
    index += 1 + Number(cell.getAttributeNS(namespace, "MergeAcross") || 0);
  }
  return values;
}

function reportDates(title, calendar) {
  const range = title.match(/^(\d{1,2}\/\d{1,2}\/\d{4})\s*-\s*(\d{1,2}\/\d{1,2}\/\d{4})$/);
  if (!range) problem("The report dates could not be read.");
  const iso = text => {
    const [month, day, year] = text.split("/");
    return [year, month.padStart(2, "0"), day.padStart(2, "0")].join("-");
  };
  const first = iso(range[1]), last = iso(range[2]);
  if (!calendar.isDay(first) || !calendar.isDay(last) || first > last || last > calendar.addDays(first, 366)) {
    problem("The report date range is invalid.");
  }
  return [first, last];
}

function readPunchReport(rows, title, calendar) {
  const [first, last] = reportDates(title, calendar);
  const datesByDay = new Map();
  for (let date = first; date <= last; date = calendar.addDays(date, 1)) {
    const day = Number(date.slice(8));
    if (datesByDay.has(day)) problem("Export a shorter Punch Report date range with unique day numbers.");
    datesByDay.set(day, date);
  }
  const punches = [];
  let employees = 0;
  for (let i = 2; i < rows.length; i++) {
    const row = rows[i];
    if (!row.some(Boolean)) continue;
    const id = clockId(row[0]?.match(/^Enroll Num:\s*(\d+)\s+Name:/i)?.[1] || "");
    if (!id || id === "0") problem("A Punch Report section lacks a valid enrollment number.");
    const headers = rows[++i], values = rows[++i];
    if (!headers?.length || !values || headers.some(day => !/^\d{1,2}$/.test(day))) {
      problem("The Punch Report day columns differ from the supported export.");
    }
    employees++;
    const used = new Set();
    for (let j = 0; j < values.length; j++) {
      if (!values[j]) continue;
      const day = Number(headers[j]), date = datesByDay.get(day);
      if (!date || used.has(day)) problem("A punch column has a missing or ambiguous date.");
      used.add(day);
      for (const time of values[j].split(/\s+/)) {
        punches.push({ id, date, time:calendar.isTime(time) ? time : "", direction:"unlabeled" });
      }
    }
  }
  if (!employees) problem("The Punch Report has no employee sections.");
  return punches;
}

export function parseAttendanceReport(xml, calendar) {
  if (/<!\s*(DOCTYPE|ENTITY)/i.test(xml)) problem("This workbook contains unsupported XML declarations.");
  const doc = new DOMParser().parseFromString(xml, "application/xml");
  const workbook = doc.documentElement;
  if (workbook.namespaceURI !== namespace || workbook.localName !== "Workbook") {
    problem("Choose a BioTouch Punch Report or Time Card Report .XLS exported directly from the clock.");
  }
  const punches = [];
  let format = "";
  for (const sheet of children(workbook, "Worksheet")) {
    const rows = children(sheet, "Table").flatMap(table => children(table, "Row")).map(cells);
    const title = rows[0]?.[0] || "";
    const current = title.startsWith("Punch Report\n") ? "Punch Report" : title;
    if (format && format !== current) problem("Upload each report type in a separate workbook.");
    format = current;
    if (format === "Punch Report") {
      for (const punch of readPunchReport(rows, title.slice("Punch Report\n".length).trim(), calendar)) punches.push(punch);
      continue;
    }
    if (format !== "Time Card Report") problem("This workbook is neither supported BioTouch attendance report.");
    const [first, last] = reportDates(rows[1]?.[0] || "", calendar);
    let id = "", punchColumns = [], headerSeen = false;
    for (const row of rows.slice(2)) {
      const employee = row[0]?.match(/^No:\s*(.*)$/i);
      if (employee) {
        id = clockId(employee[1]);
        if (!id || id === "0") problem("A time card is missing a valid BioTouch employee ID.");
        punchColumns = [];
      } else if (id && row[0] === "Date") {
        punchColumns = Array.from({ length: row.length }, (_, i) => i).slice(2)
          .filter(i => /^\((IN|OUT)\)$/.test(row[i] || ""));
        if (punchColumns.length !== 8 || punchColumns.some((column, i) =>
          column !== i + 2 || row[column] !== (i % 2 ? "(OUT)" : "(IN)"))) {
          problem("The time card punch columns differ from the supported export.");
        }
        headerSeen = true;
      } else if (id && punchColumns.length && punchColumns.some(i => row[i])) {
        if (!/^\d{1,2}\/\d{1,2}$/.test(row[0] || "")) {
          if (/^\s*\d/.test(row[0] || "")) problem("Invalid date in a time card row.");
          continue;
        }
        const day = [first.slice(0, 4), ...row[0].split("/").map(v => v.padStart(2, "0"))].join("-");
        const date = day < first ? (Number(first.slice(0, 4)) + 1) + day.slice(4) : day;
        if (!calendar.isDay(date) || date > last) problem("A punch falls outside the report date range.");
        for (const i of punchColumns) {
          if (!row[i]) continue;
          const time = row[i].match(/^1899-12-3[01]T([01]\d|2[0-3]):([0-5]\d):00(?:\.0+)?$/)?.slice(1).join(":");
          punches.push({ id, date, time, direction: i % 2 ? "out" : "in" });
        }
      }
    }
    if (!headerSeen) problem("The workbook has no BioTouch employee time card sections.");
  }
  if (!children(workbook, "Worksheet").length) problem("The workbook has no time card sheets.");
  return { format, punches };
}

export function reviewPunches(punches, people, existing, O) {
  const peopleByCode = new Map(), days = new Map();
  for (const person of people) {
    const code = clockId(person.code);
    if (code) peopleByCode.set(code, [...(peopleByCode.get(code) || []), person]);
  }
  for (const punch of punches) {
    const key = punch.id + "|" + punch.date;
    const day = days.get(key) || { id: punch.id, date: punch.date, in: new Set(), out: new Set(), unlabeled: new Set(), invalid: false };
    if (punch.time) day[punch.direction].add(punch.time);
    else day.invalid = true;
    days.set(key, day);
  }
  const rows = [];
  const draft = { people, shifts: [...existing] };
  for (const day of [...days.values()].sort((a,b) => a.date.localeCompare(b.date))) {
    if (day.used) continue;
    const result = { ...day, start: [...(day.unlabeled.size ? day.unlabeled : day.in)].sort().join(", "), end: [...day.out].join(", ") };
    const matches = peopleByCode.get(day.id) || [];
    if (matches.length === 1) result.person = matches[0];
    rows.push(result);
    if (!result.person?.active) {
      result.issue = matches.length > 1 ? "Clock ID maps to more than one profile" : "Clock ID has no active employee profile";
      continue;
    }
    if (day.invalid) { result.issue = "Unsupported punch time or nonzero seconds"; continue; }
    if (day.unlabeled.size) {
      const times = [...day.unlabeled].sort();
      if (times.length !== 2) {
        result.issue = times.length > 2 ? "Extra punches · directions unknown" : "Missing second punch · direction unknown";
        continue;
      }
      [result.start, result.end] = times;
      result.inferred = true;
    }
    if (day.in.size > 1 || day.out.size > 1) { result.issue = "Extra punches"; continue; }
    // A next-day OUT is a candidate only when both calendar rows have a single punch.
    if (!result.inferred && day.in.size === 1 && !day.out.size) {
      const next = days.get(day.id + "|" + O.addDays(day.date, 1));
      const end = next && [...next.out][0];
      if (next && !next.invalid && !next.in.size && next.out.size === 1 && end < result.start) {
        result.end = end;
        next.used = true;
      }
    }
    if (!result.start || !result.end) { result.issue = "Missing clock-in or clock-out"; continue; }
    result.overnight = result.end < result.start;
    const sameDay = existing.filter(s => s.kind === "work" && s.personId === result.person.id && s.date === day.date);
    if (sameDay.some(s => s.start === result.start && s.end === result.end)) {
      result.issue = "Already recorded";
      continue;
    }
    if (sameDay.length) { result.issue = "Existing hours on this date"; continue; }
    try {
      const entry = O.setShift(draft, { personId: result.person.id, kind: "work", date: result.date,
        start: result.start, end: result.end, pause: 0, note: day.unlabeled.size ? "BioTouch Punch Report" : "BioTouch Time Card" });
      entry.id = "biotouch-" + entry.id;
      result.entry = entry;
    } catch (error) { result.issue = error.message; }
  }
  return rows;
}
