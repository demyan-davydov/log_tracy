# Передача задачи: скрипты AI (`run_script`), 2026-12-03

Документ для того, кто продолжает работу (другая сессия, другой аккаунт). Сначала прочитать
`AGENTS.md`, затем `docs/stories/scripts.md`: там решения, план этапа 2, ход работы и ревью.

> **Устарело с этапа 3 (2026-12-03):** именованные значения (`name`, `saved`, `list_values`,
> `forget_value`) сделаны; актуальное состояние — «Ход работы» в `docs/stories/scripts.md`.

## Где работа

- Ветка `mcp-squash`, вершина `f385f2b9` (`mcp-squash: run programs of record sets over logs
  (log_script, run_script)`), поверх master `fe1bc2a5`. Не запушена, не слита.
- **Этапы 1 и 2 скриптов закоммичены** одним коммитом `f385f2b9` вместе с этим документом;
  рабочая копия чистая. В коммит вошли: пакет `source/log_script/`, `source/mcp/run_script.d`,
  `script_logs.d`, `script_answer.d`, правки `log_algebra`, `log_core/column_lookup.d`,
  `mcp/{log_session,logs,query,record_range}.d`, `utils/portable_regex.d`, зависимость
  `quickjs_ng` 0.2.1 (`dub.sdl`, `dub.selections.json`, `THIRD-PARTY-NOTICES.txt`), скрипты
  `scripts/build.mjs`, `scripts/utils/mcp-smoke.mjs` и документы (`docs/stories/scripts.md`,
  `AGENTS.md`, `.ai/knowledge/architecture.md` и другие).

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
- Проверено настоящим клиентом (Claude Code, сервер `log-tracy` через окно, 2026-12-03), замечаний
  нет: подсчет (`Case2.dlt`, 147 fatal, как у `count_by`); набор (12 записей `UDC1`, `more`,
  времена по оси лога); составной предикат (212, как у `search` в режиме `count`); `null`;
  ошибки в программе (нет колонки, плохая регулярка) со строкой, кареткой и подсказкой; лог,
  которого нет; загружающийся лог в 15 ГБ: без `partial` ответ «loading», с `partial` число по
  загруженной части и пометка; живой поток `tcp://` (logcat): без `partial`, пометка «is a
  stream: read up to #N, more may have come», второй запуск видит новые записи, число
  совпало с `search`.
- В `~/.claude.json` исправлен путь сервера `log-tracy`:
  `/Users/demiandavidov/prj/log_tracy/build/osx-aarch64-debug/log_tracy --mcp`. Новая сессия
  его подхватит, но только если работает окно приложения из той же папки: `--mcp` без окна
  завершается с кодом 1 (клиент видит `CONNECTION_CLOSED`). Для сервера без окна нужен
  `--mcp --headless` (`docs/mcp-debug.md`). После запуска окна или смены аргументов сервер
  переподключают командой `/mcp` в Claude Code.

## Что осталось

1. Сборка и тесты на Linux и Windows (этап 1 их еще не прошел; зависимость держит всю ветку).
2. Этапы 1 и 2 закоммичены (`f385f2b9`). Пуш и слияние в master — **только когда пользователь
   скажет**. Темы коммитов на ветке начинаются с `mcp-squash: `.
3. Дальше по `scripts.md`, «Этапы»: этап 3 (именованные значения), этап 4 (остальные операции,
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
