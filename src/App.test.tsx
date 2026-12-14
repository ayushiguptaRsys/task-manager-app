import { renderToStaticMarkup } from "react-dom/server";
import App from "./App";

function assertIncludes(haystack: string, needle: string, context: string) {
  if (!haystack.includes(needle)) {
    throw new Error(`Expected ${context} to include "${needle}"`);
  }
}

const markup = renderToStaticMarkup(<App />);

assertIncludes(markup, "Task Dashboard", "dashboard title");
assertIncludes(markup, "Task list", "task list heading");
assertIncludes(markup, "Prepare sprint plan", "first task item");
