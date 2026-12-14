import type { DashboardData } from "../data/dashboardData";

type DashboardPageProps = {
  data: DashboardData;
};

function DashboardPage({ data }: DashboardPageProps) {
  return (
    <section className="dashboard-page">
      <header className="dashboard-header">
        <h1>{data.title}</h1>
        <p>{data.subtitle}</p>
      </header>

      <section className="dashboard-metrics" aria-label="Dashboard metrics">
        {data.metrics.map((metric) => (
          <article key={metric.label} className="metric-card">
            <p className="metric-label">{metric.label}</p>
            <p className="metric-value">{metric.value}</p>
          </article>
        ))}
      </section>

      <section className="dashboard-list" aria-label="Task list">
        <h2>Task list</h2>
        <ul>
          {data.tasks.map((task) => (
            <li key={task.id} className="task-item">
              <div>
                <h3>{task.title}</h3>
                <p>Owner: {task.owner}</p>
              </div>
              <div className="task-meta">
                <span>{task.status}</span>
                <span>Due: {task.dueDate}</span>
              </div>
            </li>
          ))}
        </ul>
      </section>
    </section>
  );
}

export default DashboardPage;
