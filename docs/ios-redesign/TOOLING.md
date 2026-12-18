# Инструменты редизайна iOS

Аудит выполнен 18 декабря 2026 года в WSL, Linux x86_64. Утилиты и навыки установлены вне исходников и зависимостей приложения. Вложение `.agents/skills` в этом worktree попало бы в Git, поэтому выбран пользовательский каталог Codex в WSL. Права, настройки безопасности и Git не менялись.

## Окружение

| Команда | Версия | Расположение |
| --- | --- | --- |
| Codex CLI | 0.171.0 | `~/.local/bin/codex` |
| Node.js | 22.23.0 | `/usr/bin/node` |
| npm и npx | 10.9.8 | `/usr/bin/{npm,npx}` |
| Git | 2.43.0 | `/usr/bin/git` |
| Python | 3.12.3 | `/usr/bin/python3` |
| Swift | 6.2 RELEASE для Linux | `~/projects/idrug-geo-lab-20261217/swift/usr/bin/swiftc`, вне стандартного PATH |

Локальный Swift подходит для синтаксического анализа и переносимых тестов. SwiftUI, UIKit и NetworkExtension проверяются внешним Xcode. В WSL не устанавливались Xcode, XcodeBuildMCP, MobileBuildMCP, Simulator MCP и инструменты Instruments.

По [документации плагинов Codex](https://developers.openai.com/codex/plugins) и локальному `codex plugin --help` доступны `/plugins` и `codex plugin add`. В кеше обнаружены Pages, Sites, Video Tool, Work Pets, Visualize, Plugin Management, Lovable, OpenAI Templates и пакет Higgsfield. Команда `codex plugin list --json` не вернула список за 40 секунд. Кеш не подтверждает доступ к сервисам. Команда `codex mcp list --json` вернула пустой список настроенных локальных MCP. Среди предоставленных сессией инструментов нет Xcode или Codemagic MCP. Изначально в каталогах навыков были системные, прикладные, Android и Mission Control, навыков Swift не было.

## Установка и проверка

[Build iOS Apps 0.1.2](https://github.com/openai/plugins/tree/9eb71b6f05d57134d5f7ec35875f9e6bf0338eb4/plugins/build-ios-apps) указывает MIT в manifest. Проверены README, `.codex-plugin/plugin.json`, `.mcp.json` и состав девяти навыков. Полный плагин подключает XcodeBuildMCP через npx. Поэтому добавлены четыре автономных навыка из его каталога `skills`. Новых полноценных плагинов нет.

Для каждого имени в таблице установлен файл `/home/bykk/.agents/skills/<имя>/SKILL.md` с материалами `references/`. [Документация Agent Skills](https://developers.openai.com/codex/skills) предусматривает этот путь для Codex CLI. Инструкции авторов для npx проверены. Установка сделана по закреплённым ревизиям GitHub через функции проверки и копирования штатного `skill-installer`, с предварительным отбором файлов. Архивы сверены по SHA ревизий в комментариях ZIP, просмотрены лицензии, метаданные, пути и вызовы программ. Скрипты из загруженных репозиториев не запускались. Не установлены скрипты SwiftUI Expert для `xctrace`, парсер Instruments, команды и обработчики плагинов. Ссылки на эти скрипты в справочных текстах к WSL не применяются.

| Имя | Источник и ревизия | Задача | Проверка Codex |
| --- | --- | --- | --- |
| swiftui-liquid-glass | [OpenAI 9eb71b6](https://github.com/openai/plugins/tree/9eb71b6f05d57134d5f7ec35875f9e6bf0338eb4/plugins/build-ios-apps/skills/swiftui-liquid-glass) | Материалы и системные кнопки | Включён |
| swiftui-performance-audit | [OpenAI 9eb71b6](https://github.com/openai/plugins/tree/9eb71b6f05d57134d5f7ec35875f9e6bf0338eb4/plugins/build-ios-apps/skills/swiftui-performance-audit) | Зависимости, перерисовки и списки | Включён |
| swiftui-ui-patterns | [OpenAI 9eb71b6](https://github.com/openai/plugins/tree/9eb71b6f05d57134d5f7ec35875f9e6bf0338eb4/plugins/build-ios-apps/skills/swiftui-ui-patterns) | Состояния, навигация и модальные окна | Включён |
| swiftui-view-refactor | [OpenAI 9eb71b6](https://github.com/openai/plugins/tree/9eb71b6f05d57134d5f7ec35875f9e6bf0338eb4/plugins/build-ios-apps/skills/swiftui-view-refactor) | Границы представлений | Включён |
| swiftui-expert-skill | [Antoine van der Lee 5d05fea](https://github.com/AvdLee/SwiftUI-Agent-Skill/tree/5d05fea14f6a570b347ff20326a874ed8e4e5c0b/skills/swiftui-expert-skill) | Адаптивность и доступность | Включён |
| swiftui-pro | [Paul Hudson f2920b6](https://github.com/twostraws/SwiftUI-Agent-Skill/tree/f2920b63995263f57b3e198674e89a602efba6d2/swiftui-pro) | Ревью интерфейса и локализации | Включён |
| swift-concurrency | [Antoine van der Lee 73194a0](https://github.com/AvdLee/Swift-Concurrency-Agent-Skill/tree/73194a07a3f1ae43bcd0a2c985a9c49c0a8d371f/skills/swift-concurrency) | Изоляция, отмена и время жизни задач | Включён |
| swift-testing-expert | [Antoine van der Lee 798e9b1](https://github.com/AvdLee/Swift-Testing-Agent-Skill/tree/798e9b1a2bcac164d4f0c781908199e754f0bab6/swift-testing-expert) | Аудит тестов и совместимость с XCTest | Включён |

Для восьми каталогов проверены наличие, имя и совпадение установленных текстов с отобранными исходниками. Локальный запрос `skills/list` через `codex app-server --stdio` с `forceReload` и рабочим каталогом проекта вернул все восемь имён с `scope=user`, `enabled=true`, ошибок нет. В текущей сессии инструкции открыты напрямую. Выбор навыков через интерфейс доступен после обновления списка в следующем сеансе.

Отдельно рассмотрены [iOS Accessibility](https://github.com/dadederk/iOS-Accessibility-Agent-Skill), [SwiftUI Performance Audit](https://github.com/Dimillian/Skills) и [apple-docs-skill](https://github.com/Ahrentlov/apple-docs-skill). Аудит VoiceOver, Dynamic Type и визуализации покрывают справки SwiftUI Expert и Pro, проверку обновлений SwiftUI покрывает навык OpenAI. Для сверки API использованы [документы Apple](https://developer.apple.com/documentation/swiftui/), включая их представление Markdown с версиями платформ. Дополнительные обработчики запросов и дублирующие наборы не устанавливались. Советы навыков для Xcode 27 ограничены возможностями SDK Xcode 26.3.
