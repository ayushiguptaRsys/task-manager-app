import { renderToStaticMarkup } from "react-dom/server";
import Test from "./Test";

function assertIncludes(haystack: string, needle: string, context: string) {
  if (!haystack.includes(needle)) {
    throw new Error(`Expected ${context} to include "${needle}"`);
  }
}

function assertEqual<T>(actual: T, expected: T, context: string) {
  if (actual !== expected) {
    throw new Error(`Expected ${context} to be "${expected}", received "${actual}"`);
  }
}

function countOccurrences(haystack: string, needle: string) {
  return haystack.split(needle).length - 1;
}

const markup = renderToStaticMarkup(<Test />);

assertIncludes(markup, "sync branches-same line-pushed", "component text");
assertIncludes(markup, "<button>Sync</button>", "sync button");
assertIncludes(markup, "<div>sync branches-same line-pushed</div>", "text container");
assertEqual(
  countOccurrences(markup, "sync branches-same line-pushed"),
  2,
  "component text occurrence count",
);
assertEqual(countOccurrences(markup, "<button>Sync</button>"), 1, "sync button count");
