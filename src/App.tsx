import { useState } from "react";
import "./App.css";
import DashboardPage from "./components/DashboardPage";
import { dashboardData } from "./data/dashboardData";

const menuItems = ["Dashboard", "Tasks", "Calendar", "Settings", "Profile"];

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
        <DashboardPage data={dashboardData} />
      </main>
    </div>
  );
}

export default App;
