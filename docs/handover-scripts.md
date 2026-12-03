# Передача задачи: скрипты AI (`run_script`), 2026-12-03

Документ для того, кто продолжает работу (другая сессия, другой аккаунт). Сначала прочитать
`AGENTS.md`, затем `docs/stories/scripts.md`: там решения, план этапа 2, ход работы и ревью.

## Где работа

- Ветка `mcp-squash`, вершина `de27fc9b`, поверх master `fe1bc2a5`. Не запушена, не слита.
- **Этапы 1 и 2 скриптов не закоммичены** и лежат только в рабочей копии
  `/Users/demiandavidov/prj/log_tracy`. Не делать stash, reset или checkout: работа пропадет.
- Файлы этой работы (вывод `git status`):
  - новые: `source/log_script/` (весь пакет), `source/mcp/run_script.d`,
    `source/mcp/script_logs.d`, `source/mcp/script_answer.d`, `docs/stories/scripts.md`, этот файл;
  - измененные: `dub.sdl`, `dub.selections.json` (зависимость `quickjs_ng` 0.2.1),
    `THIRD-PARTY-NOTICES.txt`, `AGENTS.md`, `.ai/knowledge/architecture.md`, `docs/backlog.md`,
    `docs/building.md`, `docs/mcp-debug.md`, `docs/stories/mcp.md`, `docs/stories/record-sets.md`,
    `scripts/build.mjs`, `scripts/utils/mcp-smoke.mjs`, `source/log_algebra/{grouping,leased_log,numbers,predicate}.d`,
    `source/log_core/column_lookup.d`, `source/mcp/{log_session,logs,query,record_range}.d`,
    `source/utils/portable_regex.d`.

## Что сделано

- **Этап 1** — пакет `log_script`: QuickJS-NG поверх `log_algebra`, операции `logs`, `col`
  (`eq`, `contains`, `range`, `matches`), `re`, `text`, `and` / `or` / `not`, `where`, `count`;
  лимиты памяти, стека, строк и предикатов, срок и отмена (`ScriptStop`), защелка ошибок
  (`ScriptFaults`). Ревью сделано.
- **Этап 2** — MCP-инструмент `run_script`:
  - `mcp/run_script` (`ScriptRunner`, `ScriptSettings`): аргументы `script` (до 64 КиБ),
    `partial`, `limit` (20, предел 200). Срок программы 10 минут, ожидание очереди сканов
    агентов 30 с; очередь держится всю программу вместе с ответом;
  - `mcp/script_logs` (`ScriptLogs`): логи запуска для движка поверх
    `SessionLogs.leaseForTime`. Загружающийся лог без `partial` останавливает программу, ответ
    «loading»;
  - `mcp/script_answer`: ответ — набор (сводка, времена по оси лога, первые строки, `more`),
    число, `null`; ошибка со строкой программы и кареткой; оговорки в `notes`;
  - в `mcp/logs` появились `NoSuchLog`, `StoreRefused` (`busy`, `stopping`, `cancelled`) и
    отмена ожидания хранилища у `leaseForTime`, в том числе при отпуске вкладок.
- Ревью этапа 2 по линзам сделано, принятые находки исправлены (в `scripts.md`, «Ход работы»).
  Отклоненная находка — в `docs/backlog.md`: «Скрипты AI: поток программы держит замок сессии».
- Проверено на macOS arm64: `node scripts/test.mjs` (D, JS, `.ai/`) проходит,
  `node scripts/utils/mcp-smoke.mjs` проходит (число и набор через `run_script` по DLT в 20 МБ).
- В `~/.claude.json` исправлен путь сервера `log-tracy`:
  `/Users/demiandavidov/prj/log_tracy/build/osx-aarch64-debug/log_tracy --mcp`. Новая сессия
  его подхватит.

## Что осталось

1. **Проверка настоящим клиентом**: в новой сессии вызвать `run_script` у сервера `log-tracy`
   (подсчет, набор, ошибка в программе, загружающийся лог, поток). Пока не делалась.
2. Сборка и тесты на Linux и Windows (этап 1 их еще не прошел; зависимость держит всю ветку).
3. Коммит этапов 1 и 2 — **только когда пользователь скажет**. Темы коммитов на ветке
   начинаются с `mcp-squash: `.
4. Дальше по `scripts.md`, «Этапы»: этап 3 (именованные значения), этап 4 (остальные операции,
   несколько логов, часы), этап 5 (замеры; там же — инверсия приоритетов из backlog). Каждый
   этап начинается с плана в `scripts.md` и согласия пользователя.

## Как работать с пользователем

- Отвечать по-русски.
- Сначала план, потом код: показать план и ждать «да», в том числе после отчета ревьюеров.
- Ничего не коммитить, не пушить и не переключать ветки без просьбы.
- Не запускать приложение и не делать снимки без просьбы; мышью по рабочему столу не управлять.
- Тесты первыми: тест, увидеть, что он падает по нужной причине, затем код.
- Значения, поставленные «на пробу», не записывать в документы как решения.
- Решенные вопросы не поднимать снова: решения — в `scripts.md` («Решения пользователя»,
  «Решения по плану»).

## Команды

```sh
node scripts/test.mjs --brief                                   # все тесты
node scripts/test.mjs --brief --filter mcp.run_script --filter mcp.script   # тесты этапа 2
node scripts/build.mjs && node scripts/utils/mcp-smoke.mjs      # сборка и проверка MCP без окна
```

Ошибку сборки при `--brief` искать в `build/brief.log` (unit-threaded выводит много шума).
