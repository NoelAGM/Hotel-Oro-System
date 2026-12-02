# Hotel ORO

Use the [Hotel ORO operations portal](https://noelagm.github.io/Hotel-Oro-System/) to track employees, hours, inventory, and loans.

## Access

| Role | Access |
| --- | --- |
| Owner | Full workspace access and team account management |
| Administrator | View all workspace sections and edit employees and hours |
| Supervisor | Use the weekly Hours screen and time reports. Edit time entries and log hours in bulk. |
| Employee | View their own recorded hours with an employee code and password |

Create team logins under **Data and backups → Team accounts → Manage accounts**.

## Workflows

- In **Hours**, search by name or employee code and log one entry or use **Add hours in bulk**. New entries default to 7:00 a.m. to 3:30 p.m. with a 30-minute break.
- In **Reports**, choose **Daily headcount** or **Hours by date range**, filter the results, and download the Excel workbook.
- From an employee or item record, archive it to keep its history or restore it later. Owners can permanently delete records without history or a linked login.
- Share an employee hours link from the owner account. The shared page shows recorded hours and has a name search.

## Deployment

GitHub Pages serves `index.html`. Supabase stores the data. The migrations and Edge Functions are under `supabase/`.

The clock export importer still needs a sample file from the time clock. Standard Hotel ORO imports work with their supported formats.

