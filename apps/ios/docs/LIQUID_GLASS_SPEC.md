# LIQUID_GLASS_SPEC.md — Техническая спецификация и стандарт аудита (iOS 26 / macOS Tahoe)

> **Статус:** Нормативный инженерный стандарт для iOS 26+ (SwiftUI / UIKit) с деградацией на iOS 17–18.  
> **Источники:** Apple HIG (Materials, Adopting Liquid Glass, Applying Liquid Glass to Custom Views), WWDC25 Session 219 (*Meet Liquid Glass*), открытые AI-скиллы (`ECC / liquid-glass-design`, `Claude-Liquid-Glass-Skill`, Apple Design Skills), референсные WebGL2/WebGPU SDF-шейдеры (`iyinchao/liquid-glass-studio`, `ybouane/liquidglass`).

---

## 1. Оптическая модель: Liquid Glass vs классический Glassmorphism

Классический `glassmorphism` (iOS 7–18 `UIVisualEffectView` / CSS `backdrop-filter: blur()`) — это **плоский фильтр рассеивания**: равномерное размытие Гаусса + полупрозрачная плашка + статический 1px бордер.

**Liquid Glass** — это **физически мотивированный линзирующий метаматериал** с градиентным полем расстояний (SDF), преломлением по закону Снеллиуса, краевыми спекулярными бликами Френеля, хроматической дисперсией и адаптивной яркостью подложки.

### 1.1. Сравнительная таблица

| Параметр | Классический Glassmorphism | Apple Liquid Glass (iOS 26) |
|---|---|---|
| Геометрия | Плоский прямоугольник / скругление | 2D SDF суперэллипса / сквиркла с профилем фаски (bezel height profile) |
| Искажение фона | Нет (только равномерный blur) | **Преломление (Lensing / Refraction)** у краёв по нормали фаски |
| Граница элемента | Плоский `stroke(white.opacity(0.2))` | **Динамический блик Френеля (Specular Rim)**, реагирующий на движение/тач |
| Цвет на фаске | Однородный | Тонкая **хроматическая дисперсия** (сдвиг R/G/B по разным IOR) на границе |
| Соседние элементы | Независимые карточки, визуальный шум | **Метабол-слияние** (`GlassEffectContainer` / `smin` по SDF) при сближении |
| Контраст текста | Ручная подстройка, часто теряется | **Адаптивный luma-семплинг фона** (автопереключение light/dark глифов + автотень) |
| Назначение | Заливка карточек и фонов | **Исключительно навигационный / контрольный слой (floating chrome)** поверх контента |

### 1.2. Математическая модель рендеринга (SDF / Оптика)

1. **Signed Distance Field (SDF) и метабол-слияние:** `d_union = min(d1, d2) - h^2 * (k / 4)`, где `h = max(k - |d1 - d2|, 0) / k`.
2. **Профиль фаски и нормаль:** `h(x) = (1 - (1 - x)^4)^(1/4)`, `N = normalize(grad(SDF(p)) * h'(x) * (thickness / w), 1)`. В центре плоской области (`x = 1`) искажение нулевое — текст идеально чёткий.
3. **Преломление (Снеллиус, IOR ≈ 1.50):** `T = refract(I, N, 1.0 / 1.5)` концентрируется на фаске.
4. **Хроматическая дисперсия:** сдвиг R/G/B (`Δn ∈ [0.01, 0.03]`) только на краевой фаске.
5. **Френель (Шлик):** `F(θ) = F0 + (1 - F0)(1 - max(N·V, 0))^5`, `F0 ≈ 0.04`.

> На iOS 26+ **запрещено** имитировать Liquid Glass ручными Metal/Canvas-хаками там, где работают системные `.glassEffect()`, `GlassEffectContainer`, `.buttonStyle(.glass)` / `.glassProminent` и системные бары.

---

## 2. Иерархия, слои и градация поверхностей

- **Слой 1 — Floating Chrome (Liquid Glass):** Tab Bar (`.tabBarMinimizeBehavior(.onScrollDown)`), Navigation Toolbar, Floating Action Pills/FAB, главный интерактивный контрол (VPN Power Orb), компактные плавающие пилюли телеметрии, Popover/Menus/Alert.
- **Слой 2 — Content Layer (БЕЗ Liquid Glass):** `List` / `Form` (`.insetGrouped`), карточки локаций, сообщения чата, формы настроек, логи. Контент скроллится *под* стеклянными панелями с `.scrollEdgeEffectStyle(.soft, for: .all)`.
- **Градация:** `Small` (28–44 pt: тулбар, чипы, `spacing: 8–16`), `Medium` (капсулы, бары, FAB-меню, `spacing: 16–24`), `Large` (`.sheet`, Hero Orb ≥ 132 pt).
- **Концентричность скруглений:** `R_inner = max(R_outer - padding, 0)`.
- **`.regular` vs `.clear` + правило 35% dimming:** по умолчанию `.regular`; `.clear` только поверх медиа-фона, и при не-тёмном фоне обязателен затемняющий слой `Color.black.opacity(0.35)`. Запрещено смешивать `.regular` и `.clear` в одной группе.

---

## 3. Физика движения, интерактив и доступность

- `.interactive()` — только на кликабельных/перетаскиваемых элементах.
- Связанные состояния морфятся внутри общего `GlassEffectContainer` через `@Namespace` + `.glassEffectID(_:in:)` + `.glassEffectTransition(.matchedGeometry)`.
- Пружины: `.spring(response: 0.30, dampingFraction: 0.78)` / `.smooth(duration: 0.38–0.42)`, тактильность через `.sensoryFeedback(...)`.
- **Доступность:** все iOS 17–18 фоллбэки обязаны проверять `accessibilityReduceTransparency` и `colorSchemeContrast`; анимации обязаны проверять `accessibilityReduceMotion`; Dynamic Type без фиксированных `.frame(height:)` вокруг текста.

---

## 4. Жёсткий список антипаттернов (ЗАПРЕЩЕНО)

1. **Glass-on-Glass:** вложенность `.glassEffect()` внутри `.glassEffect()` (включая `.buttonStyle(.glass/.glassProminent)` внутри стеклянного бара).
2. **Liquid Glass на контентном слое:** строки `List`, карточки серверов, формы, сообщения, логи.
3. **Fake Glassmorphism на iOS 26** вместо нативных `.glassEffect()`.
4. **Плоские `.stroke()` рамки поверх `.glassEffect()`** (ломают системный Френель-блик).
5. **`.interactive()` на неинтерактивных элементах.**
6. **`.clear` без 35% dimming на светлом фоне или смешивание `.regular` и `.clear`.**
7. **2+ соседних `.glassEffect()` без `GlassEffectContainer`.**
8. **Бесконечные фоновые анимации в простое (`repeatForever` / `TimelineView` в idle).**
9. **Кастомный `TabBar` / `NavigationBar` вместо системных.**
10. **Игнорирование `Reduce Transparency` / `Increase Contrast` / `Reduce Motion` в фоллбэках.**
