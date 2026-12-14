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

assertIncludes(markup, "Demo On 10 Dec 2026", "strict mode app render");
assertIncludes(
  markup,
  "<button>Sync email to calendar</button>",
  "strict mode app button render",
);
