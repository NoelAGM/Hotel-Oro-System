# Hotel ORO

Use the [Hotel ORO operations portal](https://noelagm.github.io/Hotel-Oro-System/) to track employees, hours, inventory, and loans.

## Access

| Role | Access |
| --- | --- |
| Owner | Full workspace access and team account management |
| Administrator | View all workspace sections and edit employees and hours |
| Supervisor | Use Hours, Paper hours, and time reports. Edit and import time entries. |
| Viewer | See every section, team accounts, reports, and change history without editing |
| Employee | View their own recorded hours with an employee code and password |

To add a sign-in name or phone, open **Employees**, edit that person's profile, and fill **Login username**, **Login phone**, or **Login email**. A unique full name also works. Phone sign-in uses the account password; it does not send a text message.

Create team logins under **Data and backups → Team accounts → Manage accounts**. The Owner appears there as the primary account. Search the list by name, code, username, phone, or email; filter it by role. Supervisor, Administrator, and Employee accounts use an Employee profile. A Viewer may have a profile or a separate username, phone, or email. An account email is optional when another sign-in identifier is available. Existing account emails still work. For an older Supervisor or Administrator account, use **Link employee profile** in Team accounts. For your Owner account, select your own profile under **Data and backups → My sign-in profile**. Your existing Owner email keeps working.

## Workflows

- In **Hours**, filter by company, search by name or code, and log one entry or use **Same shift for many**. Open **Recorded entries** for an organized table of the week's time entries. New entries default to 7:00 a.m. to 3:30 p.m. with a 30-minute break.
- For signed papers, use **Paper hours → Copy format** when preparing a transcription from clear photos or entering rows yourself. Paste the `Date | Employee | Company | In | Out | Break | Note` table into **Paper hours**, select **Review hours**, correct every flagged row, then **Save all reviewed hours**. The site matches active Employees by exact name or code and company. It assumes a 30-minute break when the cell is blank and marks that assumption. The site stores the reviewed text and shifts, not the photos.
- Use **Data and backups → Change history** to see who changed records, with before and after values. **Paper imports** shows a separate receipt with the exact pasted table and saved shifts. History starts with the deployment of this feature; earlier edits cannot be reconstructed.
- In **Reports**, choose **Daily employee count**, **Hours by date range**, or **Transaction log**. Set dates, company, and search. Select transaction types and report sections, or uncheck a row to leave it out. The preview updates before saving. Download the daily count as a PNG image, or use **Save as PDF** and choose **Save as PDF** in the browser print dialog.
- From an employee or item record, archive it to keep its history or restore it later. Owners can permanently delete records without history or a linked login.
- Share an employee hours link from the owner account. The shared page shows recorded hours and has a name search.

## Deployment

GitHub Pages serves `index.html`. Supabase stores the data. The migrations and Edge Functions are under `supabase/`.

The time-clock export importer still needs a sample file from the time clock. Standard Hotel ORO imports work with their supported formats.


### BioTouch attendance

In the signed-in workspace, use **Hours → Import BioTouch** with either a **Time Card Report** or **Punch Report** exported directly as `.XLS` from the clock. Match each enrollment number to the employee’s numeric portal code. Leading zeros do not affect the match.

Use the Time Card Report for routine imports because it labels IN and OUT. Use the Punch Report to check recorded punch times or import a day with exactly two distinct punches after confirming the inferred IN and OUT. Review overnight Time Card entries before saving. The importer holds missing, extra, unmapped, and conflicting punches. Check the 30-minute unpaid lunch only on applicable shifts. If a file has over 300 ready shifts, save a shorter date range and reopen the file for the next range. Already-recorded intervals are skipped.

The browser reads the report locally. Confirmed shifts are stored in the authenticated workspace and are hidden from unauthenticated hours links. Apply the BioTouch Supabase migration before publishing the updated site.
