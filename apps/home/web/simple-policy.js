"use strict";

// The switches describe network-wide choices. Device and site exceptions
// still have their normal priority in the full resolver.
const simplePolicy = (() => {
  const globalRule = (config, id) =>
    config.services?.find((rule) => rule.device === "*" && rule.service === id);

  function base(config) {
    return config.default === "smart" ? (config.smart?.fallback ?? "direct") : config.default;
  }

  function selected(config, id, rule) {
    const route = rule?.route ?? config.default;
    if (route !== "smart") return route;
    return config.smart?.services[id] ?? config.smart?.fallback ?? "direct";
  }

  function service(config, id) {
    return selected(config, id, globalRule(config, id));
  }

  function scoped(config, id, mac) {
    if (mac === "*") return service(config, id);
    if (config.devices[mac] === "block") return "block";
    if (config.bypass?.[mac] === true) return "direct";
    const own = config.services?.find((r) => r.device === mac && r.service === id);
    const route = own?.route || globalRule(config, id)?.route || config.devices[mac] || config.default;
    if (route !== "smart") return route;
    return config.smart?.services[id] || config.smart?.fallback || "smart";
  }

  function toggle(config, id) {
    const rule = globalRule(config, id);
    const route = selected(config, id, rule) === "vpn" ? "direct" : "vpn";

    // Update an explicit global rule in place in the copy. A change to
    // Smart alone would leave that higher-priority override in effect.
    if (rule || config.default !== "smart") {
      const services = config.services?.slice() ?? [];
      if (rule) services[services.indexOf(rule)] = { ...rule, route };
      else services.push({ device: "*", service: id, route });
      return { ...config, services };
    }

    const profile = config.smart ?? { name: "Домашний", fallback: "direct" };
    const services = { ...profile.services };
    // Let the profile supply the route once the exception is redundant.
    if (route === profile.fallback) delete services[id];
    else services[id] = route;
    return { ...config, smart: { ...profile, services } };
  }

  function device(config, mac, route) {
    const devices = { ...config.devices };
    if (route === "auto") delete devices[mac];
    else devices[mac] = route;
    return { ...config, devices };
  }

  function preset(config, profile) {
    return { ...config, default: "smart", smart: { ...profile, services: { ...profile.services } } };
  }

  return { service, scoped, toggle, device, preset, base };
})();
