import { renderToStaticMarkup } from "react-dom/server";
import App from "./App";

function assertIncludes(haystack: string, needle: string, context: string) {
  if (!haystack.includes(needle)) {
    throw new Error(`Expected ${context} to include "${needle}"`);
  }
}

const markup = renderToStaticMarkup(<App />);
const tasksMarkup = renderToStaticMarkup(<App initialActiveMenu="Tasks" />);

assertIncludes(markup, "Open menu", "menu toggle button");
assertIncludes(markup, "Task Manager", "sidebar title");
assertIncludes(markup, "Workspace", "sidebar subtitle");
assertIncludes(markup, "Dashboard", "dashboard menu item");
assertIncludes(markup, "Tasks", "tasks menu item");
assertIncludes(markup, "Calendar", "calendar menu item");
assertIncludes(markup, "Settings", "settings menu item");
assertIncludes(markup, "Demo workspace", "content header chip");
assertIncludes(
  markup,
  "Manage your day with quick access to plans, tasks, and meetings.",
  "content header description",
);
assertIncludes(markup, "Total tasks", "first summary stat label");
assertIncludes(markup, "Completed today", "second summary stat label");
assertIncludes(markup, "Upcoming meetings", "third summary stat label");
assertIncludes(markup, "Today’s focus", "focus section heading");
assertIncludes(
  tasksMarkup,
  "Task list",
  "task list heading when tasks menu is active",
);
assertIncludes(tasksMarkup, "Finish sprint planning notes", "first task item");
