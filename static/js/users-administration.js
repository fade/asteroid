/* SPDX-License-Identifier: AGPL-3.0-or-later */
(function (root) {
  "use strict";
  const PAGE_SIZE = 100;
  const TARGET_LIMIT = 50;
  const state = {
    users: [], selected: new Set(), page: 0, sort: "username",
    ascending: true, pending: null, revision: 0, busy: false
  };

  function patternTokens(pattern) {
    const characters = Array.from(pattern);
    if (characters.length > 128) throw new Error("Patterns are limited to 128 characters.");
    if (characters.some(character => {
      const code = character.codePointAt(0);
      return code >= 0xd800 && code <= 0xdfff;
    })) throw new Error("Patterns must contain Unicode scalar characters.");
    const tokens = [];
    for (let i = 0; i < characters.length; i++) {
      const value = characters[i];
      if (value === "\\") {
        if (++i === characters.length) throw new Error("Escape a character after the final backslash.");
        tokens.push({ literal: characters[i] });
      } else if (value === "*" || value === "?") {
        tokens.push({ wildcard: value });
      } else {
        tokens.push({ literal: value });
      }
    }
    return tokens;
  }

  function patternMatches(pattern, text) {
    const tokens = patternTokens(pattern);
    const characters = Array.from(text);
    let previous = new Array(characters.length + 1).fill(false);
    previous[0] = true;
    for (const token of tokens) {
      const next = new Array(characters.length + 1).fill(false);
      next[0] = token.wildcard === "*" && previous[0];
      for (let i = 1; i <= characters.length; i++) {
        next[i] = token.wildcard === "*"
          ? previous[i] || next[i - 1]
          : previous[i - 1] &&
            (token.wildcard === "?" || token.literal === characters[i - 1]);
      }
      previous = next;
    }
    return previous[characters.length];
  }

  function compareIds(left, right) {
    return left.length - right.length || (left < right ? -1 : left > right ? 1 : 0);
  }

  function compareUsers(left, right, column, ascending) {
    let result;
    if (column === "id") {
      result = compareIds(left.id, right.id);
    } else if (column === "active" || column === "last-login" || column === "created-date") {
      const a = Number(left[column]) || 0;
      const b = Number(right[column]) || 0;
      result = a - b;
    } else {
      const a = String(left[column] || "");
      const b = String(right[column] || "");
      result = a < b ? -1 : a > b ? 1 : 0;
    }
    return (ascending ? result : -result) || compareIds(left.id, right.id);
  }

  if (typeof module !== "undefined" && module.exports) {
    module.exports = { patternMatches, patternTokens, compareUsers };
  }
  if (!root.document) return;
  const document = root.document;
  const byId = id => document.getElementById(id);
  const notify = error => root.alert(error.message || String(error));

  function element(tag, text) {
    const node = document.createElement(tag);
    if (text !== undefined) node.textContent = String(text);
    return node;
  }

  function button(text, callback) {
    const node = element("button", text);
    node.type = "button";
    node.addEventListener("click", callback);
    return node;
  }

  function invalidatePreview() {
    state.revision++;
    state.pending = null;
    byId("account-confirmation").hidden = true;
    byId("account-confirmation-input").value = "";
  }

  function visibleUsers() {
    return state.users.slice(state.page * PAGE_SIZE, (state.page + 1) * PAGE_SIZE);
  }

  function choose(ids, selected) {
    const next = new Set(state.selected);
    ids.forEach(id => selected ? next.add(id) : next.delete(id));
    if (next.size > TARGET_LIMIT) {
      notify(new Error("Select at most 50 accounts."));
      return;
    }
    state.selected = next;
    invalidatePreview();
    render();
  }

  function sortUsers(column) {
    state.ascending = state.sort === column ? !state.ascending : true;
    state.sort = column;
    state.users.sort((a, b) => compareUsers(a, b, state.sort, state.ascending));
    render();
  }

  async function post(endpoint, fields) {
    const body = new root.FormData();
    for (const [name, value] of Object.entries(fields)) body.append(name, value);
    const meta = document.querySelector("meta[name='account-csrf-token']");
    body.append("csrf-token", meta ? meta.content : "");
    const response = await root.fetch(endpoint, { method: "POST", body });
    const result = await response.json();
    const data = result.data || result;
    if (data.status !== "success") throw new Error(data.message || result.message || "Request failed.");
    return data;
  }

  function render() {
    const container = byId("users-container");
    container.replaceChildren();
    const table = element("table");
    table.className = "users-table";
    const head = element("thead");
    const heading = element("tr");
    const selectCell = element("th");
    const selectAll = element("input");
    selectAll.type = "checkbox";
    selectAll.setAttribute("aria-label", "Select the visible accounts");
    const visible = visibleUsers();
    const checked = visible.filter(user => state.selected.has(user.id)).length;
    selectAll.checked = visible.length > 0 && checked === visible.length;
    selectAll.indeterminate = checked > 0 && checked < visible.length;
    selectAll.addEventListener("change", () => choose(visible.map(user => user.id), selectAll.checked));
    selectCell.append(selectAll);
    heading.append(selectCell);
    for (const [column, label] of [
      ["id", "ID"], ["username", "Username"], ["email", "Email"], ["role", "Role"],
      ["active", "Status"], ["created-date", "Created"], ["last-login", "Last Login"]
    ]) {
      const cell = element("th");
      if (column === state.sort) cell.setAttribute("aria-sort", state.ascending ? "ascending" : "descending");
      cell.append(button(label, () => sortUsers(column)));
      heading.append(cell);
    }
    heading.append(element("th", "Actions"));
    head.append(heading);
    table.append(head);
    const body = element("tbody");
    for (const user of visible) {
      const row = element("tr");
      const cell = element("td");
      const checkbox = element("input");
      checkbox.type = "checkbox";
      checkbox.checked = state.selected.has(user.id);
      checkbox.setAttribute("aria-label", "Select account " + user.id);
      checkbox.addEventListener("change", () => choose([user.id], checkbox.checked));
      cell.append(checkbox);
      row.append(cell, element("td", user.id), element("td", user.username), element("td", user.email));
      const roleCell = element("td");
      const roles = element("select");
      roles.setAttribute("aria-label", "Role for account " + user.id);
      for (const role of ["listener", "dj", "admin"]) {
        const option = element("option", role);
        option.value = role;
        option.selected = user.role === role;
        roles.append(option);
      }
      roles.value = user.role;
      roles.addEventListener("change", async () => {
        if (state.busy) return;
        state.busy = true;
        try {
          invalidatePreview();
          await post("/api/asteroid/user/role", { "user-id": user.id, role: roles.value });
          await loadUsers();
          root.loadUserStats();
        } catch (error) { roles.value = user.role; notify(error); }
        finally { state.busy = false; }
      });
      roleCell.append(roles);
      row.append(roleCell, element("td", user.active ? "Active" : "Inactive"));
      for (const field of ["created-date", "last-login"]) {
        const value = user[field];
        const seconds = Number(value);
        const present = value !== null && value !== undefined && value !== false && value !== "";
        row.append(element("td", present && Number.isFinite(seconds)
          ? new Date(seconds * 1000).toLocaleString() : "Never"));
      }
      const actions = element("td");
      actions.append(
        button(user.active ? "Deactivate" : "Activate",
          () => previewAction(user.active ? "deactivate" : "activate", [user.id])),
        button("Delete", () => previewAction("delete", [user.id]))
      );
      row.append(actions);
      body.append(row);
    }
    table.append(body);
    container.append(table, button("Close", () => {
      invalidatePreview();
      byId("users-list-section").style.display = "none";
    }));
    byId("account-selection-count").textContent =
      state.selected.size + " selected; showing " + visible.length + " of " + state.users.length +
      " accounts (page " + (state.page + 1) + ").";
    byId("account-previous-page").disabled = state.page === 0;
    byId("account-next-page").disabled = (state.page + 1) * PAGE_SIZE >= state.users.length;
  }

  function showUsersTable(users) {
    if (!Array.isArray(users)) throw new Error("Invalid accounts response.");
    state.users = users.map(user => {
      if (typeof user.id === "number" && !Number.isSafeInteger(user.id)) {
        throw new Error("Unsafe account ID in response.");
      }
      const id = String(user.id);
      if (!/^[1-9][0-9]{0,18}$/.test(id)) throw new Error("Invalid account ID in response.");
      return { ...user, id, active: Boolean(user.active) };
    });
    state.selected.clear();
    state.page = 0;
    invalidatePreview();
    state.users.sort((a, b) => compareUsers(a, b, state.sort, state.ascending));
    render();
    byId("users-list-section").style.display = "block";
  }

  async function loadUsers() {
    try {
      const result = await (await root.fetch("/api/asteroid/users")).json();
      const data = result.data || result;
      if (data.status !== "success") throw new Error(data.message || "Cannot load accounts.");
      showUsersTable(data.users);
    } catch (error) { notify(error); }
  }

  async function previewAction(action, explicitIds) {
    if (state.busy) return;
    const ids = Array.from(explicitIds || state.selected).sort(compareIds);
    if (!ids.length || ids.length > TARGET_LIMIT) {
      notify(new Error("Select between one and fifty accounts."));
      return;
    }
    invalidatePreview();
    const revision = state.revision;
    state.busy = true;
    try {
      const data = await post("/api/asteroid/users/preview", { action, ids: ids.join(",") });
      if (revision !== state.revision) return;
      const preview = data.preview;
      state.pending = { action, ids: ids.join(","), token: preview.token, phrase: preview.confirmation };
      const details = byId("account-confirmation-details");
      details.replaceChildren(element("p", "Exact targets:"));
      const targets = element("ul");
      for (const user of preview.targets) {
        targets.append(element("li", user.username + " (#" + user.id + ")"));
      }
      details.append(targets);
      if (action === "delete") {
        details.append(element("p", "Linked records deleted, except sessions retained without attribution:"));
        const counts = element("ul");
        for (const [name, count] of Object.entries(preview.counts)) {
          counts.append(element("li", name + ": " + count));
        }
        details.append(counts, element("p", "Retained: " + preview.retained.join(", ") + "."));
      }
      byId("account-confirmation-phrase").textContent = preview.confirmation;
      byId("account-confirmation").hidden = false;
      byId("account-confirmation-input").focus();
    } catch (error) { notify(error); }
    finally { state.busy = false; }
  }

  async function confirmAction() {
    const pending = state.pending;
    if (!pending || state.busy) return;
    const confirmation = byId("account-confirmation-input").value;
    if (confirmation !== pending.phrase) {
      notify(new Error("Type the exact confirmation phrase."));
      return;
    }
    state.busy = true;
    try {
      await post("/api/asteroid/users/confirm", {
        action: pending.action, ids: pending.ids, "preview-token": pending.token, confirmation
      });
      invalidatePreview();
      await loadUsers();
      root.loadUserStats();
    } catch (error) {
      invalidatePreview();
      notify(error);
    } finally { state.busy = false; }
  }

  root.showUsersTable = showUsersTable;
  root.loadUsers = loadUsers;
  root.refreshStats = () => root.loadUserStats();
  document.addEventListener("DOMContentLoaded", () => {
    byId("account-select-pattern").addEventListener("click", () => {
      try {
        const pattern = byId("account-pattern").value;
        patternTokens(pattern);
        choose(visibleUsers().filter(user => patternMatches(pattern, user.username)).map(user => user.id), true);
      } catch (error) { notify(error); }
    });
    byId("account-clear-selection").addEventListener("click", () => choose(Array.from(state.selected), false));
    for (const action of ["activate", "deactivate", "delete"]) {
      byId("account-bulk-" + action).addEventListener("click", () => previewAction(action));
    }
    byId("account-cancel-confirmation").addEventListener("click", invalidatePreview);
    byId("account-confirm-action").addEventListener("click", confirmAction);
    byId("account-previous-page").addEventListener("click", () => {
      if (state.page > 0) { state.page--; invalidatePreview(); render(); }
    });
    byId("account-next-page").addEventListener("click", () => {
      if ((state.page + 1) * PAGE_SIZE < state.users.length) {
        state.page++; invalidatePreview(); render();
      }
    });
    loadUsers();
  });
})(typeof window === "undefined" ? globalThis : window);
