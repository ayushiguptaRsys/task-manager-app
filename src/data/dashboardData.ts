export type DashboardMetric = {
  label: string;
  value: string;
};

export type DashboardTask = {
  id: number;
  title: string;
  owner: string;
  status: "In progress" | "Pending" | "Completed" | "Overdue";
  dueDate: string;
};

export type DashboardData = {
  title: string;
  subtitle: string;
  metrics: DashboardMetric[];
  tasks: DashboardTask[];
};

export const dashboardData: DashboardData = {
  title: "Task Dashboard",
  subtitle: "Track progress, owners, and upcoming deadlines in one place.",
  metrics: [
    { label: "Total tasks", value: "16" },
    { label: "In progress", value: "5" },
    { label: "Completed", value: "8" },
    { label: "Due this week", value: "3" },
  ],
  tasks: [
    {
      id: 1,
      title: "Prepare sprint plan",
      owner: "Ayushi",
      status: "In progress",
      dueDate: "15 Dec 2026",
    },
    {
      id: 2,
      title: "Review cascade merge report",
      owner: "Rahul",
      status: "Pending",
      dueDate: "16 Dec 2026",
    },
    {
      id: 3,
      title: "Update release checklist",
      owner: "Ananya",
      status: "Completed",
      dueDate: "14 Dec 2026",
    },
    {
      id: 4,
      title: "Verify dashboard UI",
      owner: "Nikhil",
      status: "In progress",
      dueDate: "17 Dec 2026",
    },
    {
      id: 5,
      title: "Finalize project roadmap",
      owner: "Priya",
      status: "Pending",
      dueDate: "18 Dec 2026"
    }
  ],
};
