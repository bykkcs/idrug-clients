"use strict";

// Shared in the browser by all devices, lists and drafts. Search the sorted
// ASCII lines in place, without constructing a Map of tens of thousands of keys.
let smartSites = "";
function hasSmartSite(value) {
  let left = 0,
    right = smartSites.length;
  while (left < right) {
    const mid = (left + right) >>> 1;
    const start = mid === left ? left : smartSites.lastIndexOf("\n", mid - 1) + 1;
    const end = smartSites.indexOf("\n", mid);
    if (end < 0) return false;
    const key = smartSites.slice(start, end);
    if (key === value) return true;
    if (key < value) left = end + 1;
    else right = start;
  }
  return false;
}
function smartSuffix(host) {
  for (let suffix = host; suffix.includes("."); suffix = suffix.slice(suffix.indexOf(".") + 1)) {
    if (hasSmartSite(suffix)) return suffix;
  }
  return "";
}

async function loadSmartSites(catalog) {
  const count = catalog.find((s) => s.id === "blocked")?.count;
  if (!count) return;
  let text;
  if (portable) {
    text = await portableSmartSites();
  } else {
    const response = await fetch("/api/v1/smart-sites.txt");
    if (response.status === 401) throw Object.assign(new Error("Войдите в панель"), { status: 401 });
    if (response.ok) text = await response.text();
  }
  if (!text?.endsWith("\n") || text.length > 4000000) throw new Error("Список Smart недоступен.");
  let lines = 0;
  for (let i = 0; i < text.length; i++) if (text.charCodeAt(i) === 10) lines++;
  if (lines !== count) throw new Error("Список Smart обновился. Перезагрузите панель.");
  smartSites = text;
}

// Build once per plan or draft revision. Index only primitive snapshots,
// so edits to the source objects cannot change a preview mid-query.
function buildRouteResolver(config, catalog) {
  const fallback = config.default;
  const devices = new Map(Object.entries(config.devices));
  const bypass = new Map(Object.entries(config.bypass || {}));
  const only = new Map(Object.entries(config.only || {}).map(([mac, ids]) => [mac, new Set(ids)]));
  const scopes = new Map();
  const lists = new Map();
  const byDomain = new Map();
  const useBlocked =
    !!config.smart?.services.blocked || config.services?.some((r) => r.service === "blocked");
  for (const service of catalog) {
    for (const domain of service.domains) byDomain.set(domain, service.id);
  }
  const smart = config.smart && {
    fallback: config.smart.fallback,
    services: new Map(Object.entries(config.smart.services)),
  };

  function scope(device) {
    if (!scopes.has(device)) scopes.set(device, { sites: new Map(), services: new Map() });
    return scopes.get(device);
  }
  for (const rule of config.rules) scope(rule.device).sites.set(rule.domain, rule.route);
  for (const rule of config.services || []) scope(rule.device).services.set(rule.service, rule.route);

  // All domains in a list point to one device map. A domain can occur in
  // several lists when their assignments are disjoint.
  for (const list of config.lists || []) {
    const targets = new Map(Object.entries(list.devices || {}));
    if (list.route) targets.set("*", list.route);
    if (!targets.size) continue;
    const entry = { targets };
    for (const domain of list.domains) {
      const previous = lists.get(domain);
      lists.set(domain, previous ? { targets, previous } : entry);
    }
  }

  function match(device, suffixes, serviceDomain, service) {
    const shared = device === "*";
    const index = scopes.get(device);
    if (!index && !lists.size) return;
    let selected;
    for (const suffix of suffixes) {
      const route = index?.sites.get(suffix);
      if (route) return { source: shared ? "global" : "rule", domain: suffix, route };
      // Keep the most specific applicable list but continue looking for a
      // manual rule, even a broader one, in this same scope.
      if (!selected) {
        for (let entry = lists.get(suffix); entry; entry = entry.previous) {
          const via = entry.targets.get(device);
          if (via) {
            selected = { source: shared ? "global-list" : "list", domain: suffix, route: via };
            break;
          }
        }
      }
    }
    if (selected) return selected;
    if (serviceDomain) {
      const route = index?.services.get(service);
      if (route)
        return { source: shared ? "global-service" : "service", service, domain: serviceDomain, route };
    }
  }

  return (device, domain) => {
    const base = devices.get(device);
    if (base !== "block" && bypass.get(device) === true) {
      const matched = { source: "bypass", route: "direct" };
      return { matched, decision: matched };
    }
    const selected = base !== "block" && only.get(device);
    let matched, serviceDomain;
    if (base !== "block" && domain) {
      const suffixes = [];
      let suffix = domain;
      while (suffix) {
        suffixes.push(suffix);
        if (!serviceDomain && byDomain.has(suffix)) serviceDomain = suffix;
        const dot = suffix.indexOf(".");
        if (dot === -1) break;
        suffix = suffix.slice(dot + 1);
      }
      let service = byDomain.get(serviceDomain);
      if (selected) {
        if (selected.has(service)) {
          matched = { source: "only", route: "vpn", service, domain: serviceDomain };
        } else if (selected.has("blocked")) {
          const suffix = smartSuffix(domain);
          if (suffix) matched = { source: "only", route: "vpn", service: "blocked", domain: suffix };
        }
      } else {
        if (!service && useBlocked) {
          serviceDomain = smartSuffix(domain);
          if (serviceDomain) service = "blocked";
        }
        if (device !== "*") matched = match(device, suffixes, serviceDomain, service);
        matched ??= match("*", suffixes, serviceDomain, service);
      }
    }
    if (selected) matched ??= { source: "only", route: "direct" };
    matched ??= base ? { source: "device", route: base } : { source: "default", route: fallback };
    if (matched.route !== "smart" || !smart) return { matched, decision: matched };
    const service = serviceDomain && (byDomain.get(serviceDomain) || "blocked");
    const route = smart.services.get(service);
    const decision = route
      ? { source: "smart-service", service, domain: serviceDomain, route }
      : { source: "smart-default", route: smart.fallback };
    return { matched, decision };
  };
}

function resolveLocally(config, device, domain, catalog) {
  return buildRouteResolver(config, catalog)(device, domain).decision;
}
