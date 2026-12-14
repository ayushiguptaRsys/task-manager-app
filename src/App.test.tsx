import { renderToStaticMarkup } from "react-dom/server";
import App from "./App";

function assertIncludes(haystack: string, needle: string, context: string) {
  if (!haystack.includes(needle)) {
    throw new Error(`Expected ${context} to include "${needle}"`);
  }
}

const markup = renderToStaticMarkup(<App />);

assertIncludes(markup, "Demo On 10 Dec 2026", "app heading");
assertIncludes(markup, "<button>Sync email to calendar</button>", "app button");
assertIncludes(markup, "<button>Sync</button>", "nested test button");
