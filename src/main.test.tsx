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

assertIncludes(markup, "Task Dashboard", "strict mode app render");
assertIncludes(markup, "Task list", "strict mode list render");
