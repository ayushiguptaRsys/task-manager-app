import { useState } from "react";
import "./App.css";

const menuItems = ["Dashboard", "Tasks", "Calendar", "Settings"];
const quickStats = [
  { label: "Total tasks", value: "42" },
  { label: "Completed today", value: "8" },
  { label: "Upcoming meetings", value: "3" },
];

function App() {
  const [isSidebarOpen, setIsSidebarOpen] = useState(false);
  const [activeMenu, setActiveMenu] = useState(menuItems[0]);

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
          <p>Manage your day with quick access to plans, tasks, and meetings.</p>
        </header>

        <section className="stats-grid" aria-label="Quick summary">
          {quickStats.map((stat) => (
            <article key={stat.label} className="stat-card">
              <p>{stat.label}</p>
              <strong>{stat.value}</strong>
            </article>
          ))}
        </section>

        <section className="activity-card">
          <h2>Today’s focus</h2>
          <ul>
            <li>Finish sprint planning notes and share with the team.</li>
            <li>Review pending tasks and update priorities.</li>
            <li>Sync calendar and task deadlines before day-end.</li>
          </ul>
        </section>
      </main>
    </div>
  );
}

export default App;
