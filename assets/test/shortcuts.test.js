import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { formSubmitButton, modalOpen, pageSaveButton } from "../js/hooks/shortcuts.js";

describe("formSubmitButton", () => {
  it("gives the submit button of the form the target belongs to", () => {
    const button = { id: "slack-channels-submit", type: "submit" };
    const target = { form: { elements: [{ type: "text" }, { type: "button" }, button] } };

    assert.equal(formSubmitButton(target), button);
  });

  it("gives nothing when the form has no submit button", () => {
    assert.equal(formSubmitButton({ form: { elements: [{ type: "text" }] } }), null);
  });

  it("gives nothing when the target is in no form", () => {
    assert.equal(formSubmitButton({ form: null }), null);
  });

  it("gives nothing for a target with no form property, such as a link", () => {
    assert.equal(formSubmitButton({}), null);
  });
});

describe("modalOpen", () => {
  it("is true when the page shows a modal overlay or dialog", () => {
    const doc = {
      querySelector: (selector) => (selector === "div.fixed[id$='-modal'], [role='dialog']" ? { id: "project-modal" } : null)
    };

    assert.equal(modalOpen(doc), true);
  });

  it("is false when the page shows none", () => {
    assert.equal(modalOpen({ querySelector: () => null }), false);
  });
});

describe("pageSaveButton", () => {
  const save = { id: "save-project-button" };
  const inside = { id: "project-ci-command-input" };
  const page = { contains: (target) => target === inside };
  const doc = { getElementById: (id) => ({ "project-settings": page, "save-project-button": save })[id] ?? null };

  it("gives a project page's Save for a target inside the page, outside every form", () => {
    assert.equal(pageSaveButton(inside, doc), save);
  });

  it("gives nothing for a target outside the page, such as a dialog", () => {
    assert.equal(pageSaveButton({ id: "remove-channels-modal" }, doc), null);
  });

  it("gives nothing on a page that is no project's", () => {
    assert.equal(pageSaveButton(inside, { getElementById: () => null }), null);
  });
});
