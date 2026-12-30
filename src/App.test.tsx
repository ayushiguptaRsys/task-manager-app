import { renderToStaticMarkup } from "react-dom/server";
import { describe, expect, it } from "vitest";
import App from "./App";

describe("App", () => {
  it("renders sidebar and dashboard content", () => {
    const markup = renderToStaticMarkup(<App />);

    expect(markup).toContain("Open menu");
    expect(markup).toContain("Task Manager");
    expect(markup).toContain("Workspace");
    expect(markup).toContain("Dashboard");
    expect(markup).toContain("Tasks");
    expect(markup).toContain("Calendar");
    expect(markup).toContain("Settings");
    expect(markup).toContain("Demo workspace");
    expect(markup).toContain(
      "Manage your day with quick access to plans, tasks, and meetings.",
    );
    expect(markup).toContain("Total tasks");
    expect(markup).toContain("Completed today");
    expect(markup).toContain("Upcoming meetings");
    expect(markup).toContain("Today’s focus");
  });

  it("renders task list when tasks menu is active", () => {
    const tasksMarkup = renderToStaticMarkup(<App initialActiveMenu="Tasks" />);

    expect(tasksMarkup).toContain("Task list");
    expect(tasksMarkup).toContain("Finish sprint planning notes");
  });
});
