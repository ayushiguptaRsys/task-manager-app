import { renderToStaticMarkup } from "react-dom/server";
import { StrictMode } from "react";
import App from "./App";

function assertIncludes(haystack: string, needle: string, context: string) {
  if (!haystack.includes(needle)) {
    throw new Error(`Expected ${context} to include "${needle}"`);
  }
}

const markup = renderToStaticMarkup(
  <StrictMode>
    <App />
  </StrictMode>,
);

assertIncludes(
  markup,
  "Open menu",
  "strict mode menu button render",
);
assertIncludes(markup, "Dashboard", "strict mode dashboard menu render");
assertIncludes(markup, "Task Manager", "strict mode sidebar title render");
assertIncludes(markup, "Demo workspace", "strict mode header chip render");
assertIncludes(markup, "Today’s focus", "strict mode focus section render");
