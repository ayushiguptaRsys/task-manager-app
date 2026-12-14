import { useState } from "react";
import "./App.css";
import DashboardPage from "./components/DashboardPage";
import { dashboardData } from "./data/dashboardData";

const menuItems = ["Dashboard", "Tasks", "Calendar", "Settings"] as const;
type MenuItem = (typeof menuItems)[number];

const quickStats = [
  { label: "Total tasks", value: "42" },
  { label: "Completed today", value: "8" },
  { label: "Upcoming meetings", value: "3" },
];

const taskList = [
  {
    title: "Finish sprint planning notes",
    status: "In progress",
    owner: "Ayushi",
  },
  {
    title: "Review pending task priorities",
    status: "Pending",
    owner: "Rahul",
  },
  { title: "Sync calendar deadlines", status: "Completed", owner: "Ananya" },
];

type AppProps = {
  initialActiveMenu?: MenuItem;
};

function App({ initialActiveMenu = menuItems[0] }: AppProps) {
  const [isSidebarOpen, setIsSidebarOpen] = useState(false);
  const [activeMenu, setActiveMenu] = useState<MenuItem>(initialActiveMenu);

  return (
    <div className="app-layout">
      <button
        className="menu-toggle"
        type="button"
        onClick={() => setIsSidebarOpen((open) => !open)}
        aria-label="Toggle sidebar menu"
        aria-expanded={isSidebarOpen}
      >
        {isSidebarOpen ? "Close menu" : "Open menu"}
      </button>
      <aside className={`sidebar ${isSidebarOpen ? "open" : ""}`}>
        <div className="sidebar-header">
          <p className="sidebar-title">Task Manager</p>
          <p className="sidebar-subtitle">Workspace</p>
        </div>
        <nav aria-label="Sidebar menu">
          <ul className="sidebar-list">
            {menuItems.map((item) => {
              const isActive = item === activeMenu;
              return (
                <li key={item}>
                  <button
                    type="button"
                    className={`sidebar-item ${isActive ? "active" : ""}`}
                    onClick={() => setActiveMenu(item)}
                  >
                    {item}
                  </button>
                </li>
              );
            })}
          </ul>
        </nav>
      </aside>
      <main className="app-content">
        <header className="content-header">
          <p className="header-chip">Demo workspace</p>
          <h1>{activeMenu}</h1>
          <p>
            Manage your day with quick access to plans, tasks, and meetings.
          </p>
        </header>

        <section className="stats-grid" aria-label="Quick summary">
          {quickStats.map((stat) => (
            <article key={stat.label} className="stat-card">
              <p>{stat.label}</p>
              <strong>{stat.value}</strong>
            </article>
          ))}
        </section>

        {activeMenu === "Tasks" ? (
          <section className="activity-card" aria-label="Task list">
            <h2>Task list</h2>
            <ul className="task-list">
              {taskList.map((task) => (
                <li key={task.title} className="task-list-item">
                  <span>{task.title}</span>
                  <span>{task.status}</span>
                  <span>{task.owner}</span>
                </li>
              ))}
            </ul>
          </section>
        ) : (
          <section className="activity-card">
            <h2>Today’s focus</h2>
            <ul>
              <li>Finish sprint planning notes and share with the team.</li>
              <li>Review pending tasks and update priorities.</li>
              <li>Sync calendar and task deadlines before day-end.</li>
            </ul>
          </section>
        )}
      </main>
    </div>
  );
}

export default App;
