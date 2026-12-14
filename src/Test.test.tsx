import { renderToStaticMarkup } from "react-dom/server";
import { describe, expect, it } from "vitest";
import Test from "./Test";

function countOccurrences(haystack: string, needle: string) {
  return haystack.split(needle).length - 1;
}

describe("Test component", () => {
  it("renders expected sync text and button once", () => {
    const markup = renderToStaticMarkup(<Test />);

    expect(markup).toContain("sync branches-same line-pushed");
    expect(markup).toContain("<button>Sync</button>");
    expect(markup).toContain("<div>sync branches-same line-pushed</div>");
    expect(countOccurrences(markup, "sync branches-same line-pushed")).toBe(2);
    expect(countOccurrences(markup, "<button>Sync</button>")).toBe(1);
  });
});
