# iDrug — нативный интерфейс iOS 26

## Официальные источники Apple

Apple не публикует отдельную спецификацию старого скевоморфизма для iOS 26: актуальный визуальный язык — Liquid Glass. Его оптическое поведение реализует операционная система, а не приложение. Не используем сторонние шейдеры, реконструкции формул или CSS-имитации.

### Human Interface Guidelines

- [Materials](https://developer.apple.com/design/human-interface-guidelines/materials) — материал, разделение навигации и контента.
- [Layout](https://developer.apple.com/design/human-interface-guidelines/layout) — адаптивная компоновка и safe areas.
- [Color](https://developer.apple.com/design/human-interface-guidelines/color) — семантические цвета и контраст.
- [Accessibility](https://developer.apple.com/design/human-interface-guidelines/accessibility) — Dynamic Type, VoiceOver, доступность.
- [Buttons](https://developer.apple.com/design/human-interface-guidelines/buttons)
- [Tab bars](https://developer.apple.com/design/human-interface-guidelines/tab-bars)
- [Toolbars](https://developer.apple.com/design/human-interface-guidelines/toolbars)
- [Menus](https://developer.apple.com/design/human-interface-guidelines/menus)
- [Sheets](https://developer.apple.com/design/human-interface-guidelines/sheets)
- [Apple Design Resources](https://developer.apple.com/design/resources/) — актуальные системные шаблоны и SF Symbols.

### SwiftUI, WWDC25 и примеры

- [Adopting Liquid Glass](https://developer.apple.com/documentation/technologyoverviews/adopting-liquid-glass)
- [Applying Liquid Glass to custom views](https://developer.apple.com/documentation/swiftui/applying-liquid-glass-to-custom-views)
- [Meet Liquid Glass](https://developer.apple.com/videos/play/wwdc2025/219/) — материал, поведение, движение и контраст.
- [Build a SwiftUI app with the new design](https://developer.apple.com/videos/play/wwdc2025/323/)
- [GlassEffectContainer](https://developer.apple.com/documentation/swiftui/glasseffectcontainer)
- [Glass button style](https://developer.apple.com/documentation/swiftui/primitivebuttonstyle/glass)
- [Glass prominent button style](https://developer.apple.com/documentation/swiftui/primitivebuttonstyle/glassprominent)
- [TabView](https://developer.apple.com/documentation/swiftui/tabview)
- [NavigationStack](https://developer.apple.com/documentation/swiftui/navigationstack)
- [SF Symbols](https://developer.apple.com/sf-symbols/)

## Контракт реализации iDrug

| Область | Нативная реализация |
|---|---|
| Три вкладки | SwiftUI TabView, Tab, NavigationStack, системная панель. |
| Основное действие VPN | Один Button со стилем .plain внутри List. Круглый SF Symbol и текст образуют одну цель. Выбор сервера вынесен в отдельную кнопку. |
| Импорт и быстрые действия | ToolbarItem, Menu, Button, Label, SF Symbols. |
| Статус и трафик | Text, Label, ProgressView, семантические стили; без Liquid Glass. |
| Серверы | List учитывает доступную ширину и Dynamic Type. Плитка содержит соседние Button и Menu. Свайпы доступны только у вручную добавленных локаций. Выбор доступен VoiceOver. |
| Маршруты | List, Picker, Toggle, NavigationLink, стандартные поля ввода. |
| Профиль и настройки | List/Form, Section, Picker, NavigationLink, стандартные кнопки, крупные системные заголовки. |
| Поддержка | Кнопка в верхней панели профиля рядом с настройками. Ввод через TextField в safeAreaBar с одним glassEffect на iOS 26+. На iOS 16–18 используется safeAreaInset с системным цветом фона. |
| QR-сканер | Нативная камера и системный Material для информационной подложки, без самодельной оптики. |

### Правила проекта

1. Системные компоненты и стили имеют приоритет. Не воспроизводить оптику стекла через градиенты, контуры, размытие, тени, Canvas, Metal или веб-интерфейс.
2. Liquid Glass — прежде всего функциональный слой. Не превращать строки, карточки контента, статистику и сообщения в стеклянные поверхности.
3. Для прямого действия использовать стандартный стиль Button. Для оправданной отдельной функциональной поверхности — системный glassEffect. Не вкладывать стекло в стекло; для взаимодействующих соседних стеклянных элементов использовать GlassEffectContainer.
4. Сохранять семантическую иерархию текста, цвета системы, адаптивную фирменную зелёную палитру. Не полагаться исключительно на цвет для обозначения подключения и выбора сервера.
5. Интерактивная область — не менее 44×44 pt там, где она задаётся приложением. У текста нет фиксированной высоты. Использовать Dynamic Type, VoiceOver labels, ViewThatFits; при accessibility-размерах показывать серверы списком.
6. Использовать три вкладки VPN, «Маршруты» и «Профиль». Плюс импорта располагается в верхней панели VPN. Вкладки свободны от плавающих кнопок.
7. iOS 26+ отрисовывает стекло непосредственно системными API. На поддерживаемых предыдущих версиях OS — стандартные bordered/borderedProminent и материалы UIKit/SwiftUI, а не имитация iOS 26.
8. Не менять сетевые запросы, авторизацию, маршрутизацию, хранение конфигов или VPN-ядро в рамках визуального редизайна.

Изменения и границы проверок описаны в [аудите интерфейса от 26 декабря](UI_AUDIT_2026-12-26.md).

## Проверка на физическом iPhone

- [ ] Сборка с iOS 26 SDK и установка на физическое устройство.
- [ ] Светлая и тёмная темы, увеличенный контраст, уменьшение прозрачности и движения.
- [ ] Dynamic Type, VoiceOver, порядок фокуса и читаемость обозначений.
- [ ] Три вкладки, системные меню, чат и настройки в профиле, клавиатура.
- [ ] Соединение/отключение, счётчики трафика, переключение сервера, импорт и удаление.
- [ ] Маршруты, профиль, оплаты, настройки и реальная отправка сообщений поддержки.
- [ ] Проверка легаси-стилей на минимальной поддерживаемой iOS.

Статический аудит исходников не заменяет сборку Xcode и проверку системного рендеринга на устройстве.
