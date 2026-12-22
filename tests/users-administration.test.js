/* SPDX-License-Identifier: AGPL-3.0-or-later */
/* Synthetic DOM/fetch boundaries; optional input is captured Parenscript output. */
"use strict";
const assert = require("node:assert/strict");
const fs = require("node:fs");
const vm = require("node:vm");
const path = require("node:path");
const source = path.join(__dirname, "../static/js/users-administration.js");
const { patternMatches, patternTokens, compareUsers } = require(source);
let assertions = 0;
function check(value, message) { assertions++; assert.ok(value, message); }
function equal(actual, expected) { assertions++; assert.deepEqual(actual, expected); }

check(patternMatches("?", "😀"));
check(!patternMatches("?", "e\u0301"));
check(patternMatches("??", "e\u0301"));
check(!patternMatches("é", "e\u0301"));
check(!patternMatches("ADMIN", "admin"));
check(patternMatches("\\*\\?", "*?"));
check(patternMatches("a*?z", "a😀z"));
check(patternMatches("*".repeat(128), "a".repeat(2000)));
assertions++; assert.throws(() => patternTokens("a".repeat(129)));
assertions++; assert.throws(() => patternTokens("\\"));
assertions++; assert.throws(() => patternTokens("\ud800"));
check(compareUsers({ id: "1", "last-login": 9 }, { id: "2", "last-login": 100 },
  "last-login", true) < 0);
check(compareUsers({ id: "1", active: false }, { id: "2", active: true }, "active", true) < 0);

class Node {
  constructor(tag) {
    this.tag = tag;
    this.children = [];
    this.listeners = {};
    this.attributes = {};
    this.style = {};
    this.value = "";
    this.hidden = true;
    this._text = "";
  }
  append(...nodes) { this.children.push(...nodes); }
  replaceChildren(...nodes) { this.children = nodes; this._text = ""; }
  set textContent(value) { this._text = String(value); this.children = []; }
  get textContent() { return this._text + this.children.map(node => node.textContent).join(""); }
  set innerHTML(value) { throw new Error("Unexpected HTML interpolation: " + value); }
  get innerHTML() {
    return this.textContent.replaceAll("&", "&amp;").replaceAll("<", "&lt;").replaceAll(">", "&gt;");
  }
  setAttribute(name, value) { this.attributes[name] = value; }
  addEventListener(name, callback) {
    (this.listeners[name] ||= []).push(callback);
  }
  async emit(name) {
    for (const callback of this.listeners[name] || []) await callback({ target: this });
  }
  focus() { this.focused = true; }
}

const elements = new Map();
const created = [];
const events = {};
const document = {
  getElementById(id) {
    if (!elements.has(id)) elements.set(id, new Node("div"));
    return elements.get(id);
  },
  createElement(tag) {
    const node = new Node(tag);
    created.push(node);
    return node;
  },
  querySelector() { return document.meta; },
  addEventListener(name, callback) { (events[name] ||= []).push(callback); },
  meta: { content: "synthetic-csrf-token" }
};
const malicious = '<img src=x onerror="alert(1)">';
let users = Array.from({ length: 205 }, (_, i) => ({
  id: i + 1, username: i === 2 ? malicious : "User" + String(i + 1).padStart(3, "0"),
  email: "user" + String(205 - i).padStart(3, "0") + "@example.invalid",
  role: "listener", active: true, "created-date": i + 1, "last-login": i + 9
}));
const posts = [];
const alerts = [];
let deferPreview = null;
class FormData {
  constructor() { this.values = new Map(); }
  append(name, value) { this.values.set(name, String(value)); }
}
const context = {
  document, FormData, console, alert: text => alerts.push(text), confirm: () => true,
  setInterval: () => 0,
  fetch: async (url, options) => {
    if (!options) {
      return { json: async () => ({ status: "success", users, stats: {} }) };
    }
    const fields = Object.fromEntries(options.body.values);
    posts.push({ url, method: options.method, fields });
    if (url.endsWith("/preview")) {
      if (deferPreview) await deferPreview;
      return { json: async () => ({ data: {
        status: "success", preview: {
          token: "synthetic-preview-token", action: fields.action,
          confirmation: fields.action.toUpperCase() + " " + fields.ids,
          targets: fields.ids.split(",").map(id => users.find(user => String(user.id) === id)),
          counts: { playlists: 2, listener_sessions: 1 },
          retained: ["Aggregate statistics", "Audit records", "Avatar files", "Generated files"]
        }
      } }) };
    }
    return { json: async () => ({ status: "success", changed: fields.ids?.split(",").length }) };
  }
};
context.window = context;
context.globalThis = context;
vm.createContext(context);
if (process.argv[2]) {
  vm.runInContext(fs.readFileSync(process.argv[2], "utf8"), context);
} else {
  context.loadUserStats = () => {};
}
vm.runInContext(fs.readFileSync(source, "utf8"), context);
const byId = id => document.getElementById(id);
const rows = () => byId("users-container").children[0].children[1].children;
const heading = () => byId("users-container").children[0].children[0].children[0].children;
const selectedCount = () => Number(byId("account-selection-count").textContent.split(" ")[0]);
const flush = () => new Promise(resolve => setImmediate(resolve));

async function run() {
  for (const callback of events.DOMContentLoaded || []) await callback();
  await flush();
  equal(rows().length, 100);
  check(byId("users-container").textContent.includes(malicious));
  check(!created.some(node => ["img", "script"].includes(node.tag)));
  const firstCheckbox = rows()[0].children[0].children[0];
  firstCheckbox.checked = true;
  await firstCheckbox.emit("change");
  equal(selectedCount(), 1);
  const selectedId = firstCheckbox.attributes["aria-label"];
  await heading()[3].children[0].emit("click");
  equal(selectedCount(), 1);
  await heading()[3].children[0].emit("click");
  equal(selectedCount(), 1);
  check(rows().some(row => {
    const box = row.children[0].children[0];
    return box.checked && box.attributes["aria-label"] === selectedId;
  }));
  await byId("account-clear-selection").emit("click");
  await heading()[2].children[0].emit("click");
  await byId("account-next-page").emit("click");
  await byId("account-next-page").emit("click");
  equal(rows().length, 5);
  byId("account-pattern").value = "User20?";
  await byId("account-select-pattern").emit("click");
  equal(selectedCount(), 5);
  await byId("account-clear-selection").emit("click");
  await byId("account-previous-page").emit("click");
  await byId("account-previous-page").emit("click");
  const all = heading()[0].children[0];
  all.checked = true;
  await all.emit("change");
  equal(selectedCount(), 0);
  const boxes = rows().slice(0, 51).map(row => row.children[0].children[0]);
  for (const box of boxes) { box.checked = true; await box.emit("change"); }
  equal(selectedCount(), 50);
  check(alerts.some(message => message.includes("at most 50")));

  users = [
    { id: 17, username: malicious, email: malicious, role: "listener", active: true,
      "created-date": 0 },
    { id: 18, username: "😀", email: "e@example.invalid", role: "dj", active: false }
  ];
  await context.loadUsers();
  equal(rows().find(row => row.children[1].textContent === "17").children[6].textContent,
    new Date(0).toLocaleString());
  const box = rows().find(row => row.children[1].textContent === "17").children[0].children[0];
  box.checked = true;
  await box.emit("change");
  await byId("account-bulk-delete").emit("click");
  equal(posts.at(-1).fields.ids, "17");
  check(!("pattern" in posts.at(-1).fields));
  equal(byId("account-confirmation-phrase").textContent, "DELETE 17");
  check(byId("account-confirmation-details").textContent.includes(malicious + " (#17)"));
  check(byId("account-confirmation-details").textContent.includes("playlists: 2"));
  check(byId("account-confirmation-details").textContent.includes("Avatar files"));
  byId("account-confirmation-input").value = "yes";
  const before = posts.length;
  await byId("account-confirm-action").emit("click");
  equal(posts.length, before);
  await heading()[2].children[0].emit("click");
  byId("account-confirmation-input").value = "DELETE 17";
  await Promise.all([
    byId("account-confirm-action").emit("click"),
    byId("account-confirm-action").emit("click")
  ]);
  equal(posts.filter(post => post.url.endsWith("/confirm")).length, 1);
  const confirmation = posts.find(post => post.url.endsWith("/confirm"));
  equal(confirmation.fields.ids, "17");
  equal(confirmation.fields["preview-token"], "synthetic-preview-token");
  equal(confirmation.fields.confirmation, "DELETE 17");
  check(posts.every(post => post.method === "POST" &&
    post.fields["csrf-token"] === "synthetic-csrf-token" && !post.url.includes("token")));
  check(byId("account-confirmation").hidden);

  const next = rows()[0].children[0].children[0];
  next.checked = true;
  await next.emit("change");
  let release;
  deferPreview = new Promise(resolve => { release = resolve; });
  const pending = byId("account-bulk-delete").emit("click");
  await flush();
  await byId("account-clear-selection").emit("click");
  release();
  await pending;
  check(byId("account-confirmation").hidden);
  check(!created.some(node => Object.keys(node.attributes).some(name => name.startsWith("on"))));
  equal(typeof context.refreshStats, "function");
  console.log("USERS-ADMINISTRATION: " + assertions + " assertions passed (synthetic DOM/fetch).");
}
run().catch(error => { console.error(error); process.exitCode = 1; });
