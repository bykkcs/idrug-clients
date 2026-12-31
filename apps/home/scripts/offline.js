// Standalone panel. Only settings are stored, never traffic samples.
const offlineDemo = (() => {
  const data = DEMO_FIXTURE;
  const catalog = SERVICE_CATALOG;
  const key = "idrug-home.settings.v2";
  const validate = (config) => validateConfig(config, catalog);
  const fallback = () => ({
    version: 1,
    config: structuredClone(data.config),
  });

  function load() {
    let raw, legacy=false;
    try {
      raw = localStorage.getItem(key);
      if (raw === null && typeof toSmartPlan === "function") {
        raw = localStorage.getItem("idrug-home.settings.v1");
        legacy = raw !== null;
      }
    } catch {
      return { ...fallback(), warning: "Хранилище браузера недоступно. Изменения сохранить нельзя." };
    }
    if (raw === null) return fallback();
    try {
      const current = JSON.parse(raw);
      if (
        Number.isSafeInteger(current?.version) &&
        current.version > 0 &&
        Object.keys(current).length === 2 &&
        Object.hasOwn(current, "config")
      ) {
        current.config = validate(current.config);
        if (legacy) {
          current.config = validate(toSmartPlan(current.config, true));
        }
        return current;
      }
    } catch {
      // Preserve the original value. A failed read must never reset a saved plan.
    }
    return { ...fallback(), warning: "Не удалось прочитать настройки. Исходные данные не изменены." };
  }

  function save(config, version) {
    config = validate(config);
    const current = load();
    if (current.warning) throw new Error(current.warning);
    if (current.version !== version) {
      throw new Error("Настройки изменились в другой вкладке. Обновите страницу перед сохранением.");
    }
    if (JSON.stringify(config) === JSON.stringify(current.config)) return current;
    if (version === Number.MAX_SAFE_INTEGER) throw new Error("Исчерпан диапазон версий плана.");
    const raw = JSON.stringify({ version: version + 1, config });
    let persisted;
    try {
      localStorage.setItem(key, raw);
      persisted = localStorage.getItem(key);
    } catch {
      throw new Error(
        "Не удалось подтвердить сохранение. Проверьте доступ и свободное место в хранилище браузера.",
      );
    }
    if (persisted !== raw)
      throw new Error("Сохранение не подтверждено. Обновите страницу и проверьте настройки.");
    return JSON.parse(raw);
  }

  const resolve = (config, device, domain) => resolveLocally(config, device, domain, catalog);
  return { data, catalog, load, save, validate, resolve };
})();
