const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const vm = require("node:vm");
const path = require("node:path");

function setup(response, error) {
  const calls = { menus: [], messages: [], tabs: [] };
  let clicked;
  let installed;
  const chrome = {
    runtime: {
      onInstalled: { addListener: (listener) => { installed = listener; } },
      lastError: error,
      getURL: (file) => `chrome-extension://test/${file}`,
      sendNativeMessage: (host, message, callback) => {
        calls.messages.push({ host, message });
        callback(response);
      }
    },
    contextMenus: {
      onClicked: { addListener: (listener) => { clicked = listener; } },
      removeAll: (callback) => callback(),
      create: (options) => calls.menus.push(options)
    },
    tabs: { create: (options) => calls.tabs.push(options) }
  };
  const source = fs.readFileSync(path.join(__dirname, "../../chrome-extension/background.js"), "utf8");
  vm.runInNewContext(source, { chrome, URL, encodeURIComponent });
  return { calls, installed, clicked };
}

test("adds link menu and forwards the selected link", () => {
  const { calls, installed, clicked } = setup({ ok: true });
  installed();
  assert.equal(calls.menus[0].id, "kiki-download-link");
  assert.equal(calls.menus[0].contexts[0], "link");
  clicked({ menuItemId: "kiki-download-link", linkUrl: "https://example.com/a?x=1&y=2" });
  assert.equal(calls.messages[0].host, "local.kiki.downloader");
  assert.equal(calls.messages[0].message.url, "https://example.com/a?x=1&y=2");
  assert.equal(calls.tabs.length, 0);
});

test("shows errors for unsupported links and unavailable host", () => {
  const unsupported = setup();
  unsupported.clicked({ menuItemId: "kiki-download-link", linkUrl: "file:///etc/passwd" });
  assert.equal(unsupported.calls.messages.length, 0);
  assert.match(unsupported.calls.tabs[0].url, /error\.html#/);

  const missing = setup(undefined, { message: "Host not found" });
  missing.clicked({ menuItemId: "kiki-download-link", linkUrl: "https://example.com/a" });
  assert.match(decodeURIComponent(missing.calls.tabs[0].url), /Host not found/);
});
