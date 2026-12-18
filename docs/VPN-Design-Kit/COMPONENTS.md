# Выбор нативных компонентов

Компоненты в одной строке решают похожую задачу. Их поведение и доступность могут отличаться. Перед реализацией сверь сигнатуру и версию в SDK. Полный системный каталог доступен в [источниках](SOURCES.md).

| Задача | SwiftUI | UIKit | Применение |
|---|---|---|---|
| Переход | NavigationStack, NavigationLink | UINavigationController | Экран сервера |
| Колонки | NavigationSplitView | UISplitViewController | Каталог на iPad |
| Разделы | TabView | UITabBarController | Основные вкладки |
| Команды | toolbar, ToolbarItem | UIBarButtonItem | Помощь, обновление |
| Список | List, Section | UITableView | Локации |
| Сетка | LazyVGrid | UICollectionView | Набор вариантов оформления |
| Параметры | Form | UITableView с insetGrouped | Настройки |
| Поиск | searchable | UISearchController | Страна, город |
| Выбор | Picker | UISegmentedControl, UIPickerView | Взаимоисключающие варианты |
| Переключатель | Toggle | UISwitch | Сохранённое булево значение |
| Действие | Button | UIButton | Подключить |
| Группа команд | Menu | UIMenu | Сортировка |
| Контекст | contextMenu | UIContextMenuInteraction | Дополнительные действия |
| Свайп | swipeActions | UISwipeActionsConfiguration | Удалить с подтверждением |
| Ввод | TextField, SecureField | UITextField | Имя и секрет |
| Длинный ввод | TextEditor | UITextView | Обращение в поддержку |
| Пояснение | Text, Label | UILabel, UIImageView | Статус и символ |
| Ожидание | ProgressView | UIActivityIndicatorView | Старт туннеля |
| Прогресс | ProgressView(value:) | UIProgressView | Известный объём загрузки |
| Пустой экран | ContentUnavailableView | UIContentUnavailableConfiguration | Пустая выдача |
| Обновление | refreshable | UIRefreshControl | Перечитать список |
| Дополнительные сведения | DisclosureGroup | UICellAccessory.outlineDisclosure | Диагностика |
| Лист | sheet | UISheetPresentationController | Фильтры |
| Всплывающее окно | popover | UIPopoverPresentationController | Настройки на iPad |
| Предупреждение | alert | UIAlertController | Ошибка, требующая решения |
| Подтверждение | confirmationDialog | UIAlertController с actionSheet | Удаление |
| Обмен | ShareLink | UIActivityViewController | Очищенная диагностика |
| Импорт | fileImporter | UIDocumentPickerViewController | Локальный файл |
| Тактильный отклик | sensoryFeedback | UINotificationFeedbackGenerator | Подтверждённая смена состояния |
| Системный эффект | glassEffect | UIGlassEffect | Отдельный нестандартный контрол |

Для iOS 16 доступны NavigationStack и NavigationSplitView. Для ContentUnavailableView и sensoryFeedback на более ранних, чем iOS 17, системах предусмотрите обычную группу Label и Button и при необходимости генератор отклика UIKit. Для API стекла требуется подходящий SDK и проверка доступности iOS 26.
