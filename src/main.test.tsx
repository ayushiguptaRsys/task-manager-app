import { renderToStaticMarkup } from "react-dom/server";
import { StrictMode } from "react";
import { describe, expect, it } from "vitest";
import App from "./App";

describe("main app render", () => {
  it("renders in strict mode", () => {
    const markup = renderToStaticMarkup(
      <StrictMode>
        <App />
      </StrictMode>,
    );

    expect(markup).toContain("Task Manager");
    expect(markup).toContain("Today’s focus");
  });
});
