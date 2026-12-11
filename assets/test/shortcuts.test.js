import assert from "node:assert/strict";
import { describe, it } from "node:test";
import {
  enterSubmitTarget,
  formSubmitButton,
  modalOpen,
  pageSaveButton,
  submitsOnEnter
} from "../js/hooks/shortcuts.js";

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

describe("submitsOnEnter", () => {
  const textarea = { tagName: "TEXTAREA", readOnly: false, disabled: false, hasAttribute: () => false };
  const enter = (overrides = {}) => ({ key: "Enter", target: textarea, defaultPrevented: false, ...overrides });

  it("is true for a plain Enter in a textarea", () => {
    assert.equal(submitsOnEnter(enter()), true);
  });

  it("is false for Shift+Enter, which makes a new line", () => {
    assert.equal(submitsOnEnter(enter({ shiftKey: true })), false);
  });

  it("is false for Enter with Cmd, Ctrl or Alt held", () => {
    assert.equal(submitsOnEnter(enter({ metaKey: true })), false);
    assert.equal(submitsOnEnter(enter({ ctrlKey: true })), false);
    assert.equal(submitsOnEnter(enter({ altKey: true })), false);
  });

  it("is false while an input method is composing", () => {
    assert.equal(submitsOnEnter(enter({ isComposing: true })), false);
    assert.equal(submitsOnEnter(enter({ keyCode: 229 })), false);
  });

  it("is false when the textarea's own hook already took the key", () => {
    assert.equal(submitsOnEnter(enter({ defaultPrevented: true })), false);
  });

  it("is false for a read-only or disabled textarea", () => {
    assert.equal(submitsOnEnter(enter({ target: { ...textarea, readOnly: true } })), false);
    assert.equal(submitsOnEnter(enter({ target: { ...textarea, disabled: true } })), false);
  });

  it("is false for a textarea that sends to someone outside Rail, such as a customer in Intercom", () => {
    const external = { ...textarea, hasAttribute: (name) => name === "data-external" };

    assert.equal(submitsOnEnter(enter({ target: external })), false);
  });

  it("is false outside a textarea", () => {
    assert.equal(submitsOnEnter(enter({ target: { tagName: "INPUT" } })), false);
    assert.equal(submitsOnEnter(enter({ key: "a" })), false);
  });
});

describe("enterSubmitTarget", () => {
  const noPage = { getElementById: () => null };

  it("gives the form's submit button", () => {
    const button = { type: "submit" };
    const textarea = { form: { elements: [button], hasAttribute: () => true } };

    assert.equal(enterSubmitTarget(textarea, noPage), button);
  });

  it("gives a project page's Save for a textarea on the page", () => {
    const save = { id: "save-project-button" };
    const textarea = { form: null };
    const page = { contains: (target) => target === textarea };
    const doc = { getElementById: (id) => ({ "project-settings": page, "save-project-button": save })[id] ?? null };

    assert.equal(enterSubmitTarget(textarea, doc), save);
  });

  it("gives the form itself when it submits to LiveView but has no submit button", () => {
    const form = { elements: [], hasAttribute: (name) => name === "phx-submit" };

    assert.equal(enterSubmitTarget({ form }, noPage), form);
  });

  it("gives nothing for a form that only saves as you type", () => {
    const form = { elements: [], hasAttribute: () => false };

    assert.equal(enterSubmitTarget({ form }, noPage), null);
  });

  it("gives nothing for a textarea in no form", () => {
    assert.equal(enterSubmitTarget({ form: null }, noPage), null);
  });
});
