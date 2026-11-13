# Проверка релиз-кандидата — 2026-09-13

Проект: `/home/bykk/projects/iDrugConnections-googleplay`.
Версия: **2.0.76 (95)**; пакет `pw.idrug.connections`; min API 24, target API 36, ARM64.
Это локально проверенный подписанный RC, **не подтверждение готовности к публикации**.

## Результаты

| Проверка | Результат |
|---|---|
| `testGoogleplayUnitTest` | 233 теста, 0 ошибок, 0 пропусков |
| `bundleGoogleplay` / `assembleGoogleplay` | Успешно, production signing |
| `lintVitalGoogleplay` | Успешно |
| `lintGoogleplay` | 0 ошибок, 206 предупреждений |
| `bundletool 1.18.3 validate` | AAB проходит структурную проверку |
| AAB bundle config | `PAGE_ALIGNMENT_16K` |
| APK `apksigner verify` | Успешно, APK Signature Scheme v2, один подписант |
| APK `zipalign -c -P 16 4` | Успешно |
| AAB JAR signature | `jar verified`; дополнительно прочитаны/проверены все 668 payload entries через verifying JarFile, неподписанных: 0 |
| Подпись AAB и APK | Одинаковый сертификат текущего ключа iDrug |
| Нативные библиотеки AAB и APK | Все 6: LOAD и конец GNU_RELRO выровнены под 16 КБ; нет writable+executable LOAD |
| Manifest | Нет `REQUEST_INSTALL_PACKAGES`, `profileable` и debug-флага; правильные пакет/SDK/версия |
| OTA / внешние покупки | OTA-классы/интерфейс/installer-путь удалены; нет старого API оплаты, Telegram-привязки и ссылок провайдера в UI |
| Backend | 112 тестов проходят; политика RU, Integrity, отзыв сессий, одноразовые разрешения и повторы оплаты проверены с mock Google/provider |
| Prague deployment | Основной backend и бот active, readiness HTTP 200; временный процесс остановлен; резервные копии до/после обновления успешны |
| Публичная страница удаления | HTTP 200; Playwright: 360/1280 px, 200% текст без горизонтального переполнения, keyboard focus, правильный mailto, нет сторонних запросов |
| Нативные исходники | Публичный архив скачан, SHA-256 совпадает; все 6 нативных библиотек побайтово совпадают с RC 94 |
| Экспорт в Windows Downloads | AAB/APK скопированы, SHA-256 совпадают с результатом сборки |
| Устройства/эмуляторы | Подключённых ADB-устройств и настроенных AVD нет: runtime-тесты не выполнены |

Полный Lint запускался отдельно от release/vital analysis, с одним worker;
итоговый запуск успешен. Правила Lint ради обхода ошибок не отключались.

206 предупреждений включают рекомендации KTX/обновления зависимостей, опечатки,
неиспользуемые ресурсы, иконки, синхронное сохранение preferences и ограничение ARM64.
`OldTargetApi` относится к наличию SDK 37, при этом target здесь намеренно 36.
`InlinedApi` для NOT_SUSPENDED влияет на дополнительный балл выбора сети, а не на
разрешение соединения; на старых API capability отсутствует. Отчёт приложен целиком;
утверждение «вообще нет предупреждений/багов» из этих проверок не следует.

JDK jarsigner предупреждает о self-signed сертификате, отсутствии timestamp и порядке
MANIFEST.MF для потокового JarInputStream. AAB создан штатным AGP; случайный доступ
verifying JarFile проверил все payload entries, bundletool подтвердил структуру.
Фактическая загрузка в Play Console и проверка ключа Play App Signing ещё не выполнялись.

## Подпись

SHA-256 сертификата:

```text
A4:8E:87:9E:42:49:DB:E2:F5:72:DD:88:ED:95:27:F0:22:24:1C:0F:38:35:80:71:FD:EE:01:68:55:CD:8D:3E
```

SHA-1 для проверки Firebase OAuth:

```text
A6:BD:6D:58:04:88:94:6B:6D:F5:9F:EA:BA:24:DF:AD:1D:F5:D4:57
```

Закрытый ключ и пароль в проект/релизный комплект не копировались.

## Артефакты

| Файл | Размер, байт | SHA-256 |
|---|---:|---|
| iDrugConnections-Play-2.0.76-95.aab | 38525800 | `eb4835889513e7a8787bace071a5efabb5a4c121b7a0c1b877491352735d5b28` |
| iDrugConnections-Play-2.0.76-95.apk | 46986430 | `1ceed191ac5a567966a4351050afec4e6a4a4bb5f6b73adb4093e6f0d7424b09` |

Также приложены mapping-95.txt, native-debug-symbols-95.zip и native-sources-2.0.75-94.tar.gz.
Имя архива исходников сохранено: нативный код между версиями 94 и 95 не изменился.
Архив символов содержит дополнительные metadata для ABI транзитивной зависимости;
в самом приложении упакована только ARM64. Для уже stripped AmneziaWG отдельные
полные debug symbols недоступны в исходном AAR.

## Непройденные внешние этапы

- Payment API реализован и развёрнут, но **RU-покупки сейчас тоже закрыты**:
  `PLAY_EXTERNAL_PAYMENTS_ENABLED=0`. Нужны Play Console/Cloud linking, проверка прав
  декодирования Integrity и настоящие RU/non-RU установки из тестового трека.
- Не проверены реальный Google Play country flow, Google login, платежи и полный
  цикл удаления аккаунта. Mock-тесты не заменяют проверки Google и платёжного провайдера.
- Опубликована [страница запроса удаления](https://idrug.pw/account-deletion),
  контакт iDrug LLC / idrugllc@gmail.com. Она открывает письмо, а не удаляет аккаунт.
  Страна/адрес регистрации, сроки и исполнение удаления во всех хранилищах ещё
  требуют подтверждения. Android privacy policy остаётся черновиком; существующая
  общая `/privacy` не заменялась и не считается утверждённой политикой Android-релиза.
- Не выполнены реальные VPN/DNS/маршрутизация/плитка/battery и 16-КБ runtime-тесты.
- Не настроены Play Console, организация, RU-distribution, App Signing, app access,
  Data safety/VPN/FGS declarations; не предоставлены реальные скриншоты/видео.
- Соответствующий модифицированный native source архив уже
  [опубликован](https://idrug.pw/downloads/source/native-sources-2.0.75-94.tar.gz)
  и указан в notices внутри RC 95.

Полный список и порядок: [RELEASE_CHECKLIST.md](RELEASE_CHECKLIST.md).
