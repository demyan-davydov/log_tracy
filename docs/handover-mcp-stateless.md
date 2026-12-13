# Передача задачи: `mcp-stateless`, исправления по ревью этапа 5 (2026-12-14)

Документ для того, кто продолжает работу (другая сессия, другой аккаунт). Прочитать по порядку:

1. `AGENTS.md`.
2. `docs/stories/mcp-stateless.md`: решения пользователя, планы и «Сделано» каждого этапа; этап 5 — с «Этап 5»
   до «Этап 6».
3. В `.ai/knowledge/architecture.md` — пункт `mcp/`; в `.ai/knowledge/ui.md` — страница MCP.
4. Этот документ целиком.

## Где работа

- **Ветка:** `mcp-stateless`, сделана от `mcp-squash` 71d8bc22. Ничего не запушено, в `master` и `mcp-squash`
  не слито. Пушить и сливать — только по слову пользователя.
- **Коммиты этапа 5:** с `4e64a1a6` (5-0) по `0aa306a2`:
  - `4e64a1a6` — 5-0;
  - `4c267067` — 5a;
  - `2fe9ba59` — 5b;
  - `f9818c63` — 5c;
  - `ce6d569b` — 5d-1;
  - `32f58a17` — 5d-2, страница MCP;
  - `0aa306a2` — 5d-3, окно без сессий.

  База ревью — `335c3dfa` (этап 4).
- **Сейчас (2026-12-14, вечер):** все пункты ниже сделаны, не закоммичены; тесты, сборка, mcp-smoke, i18n и
  контекст `.ai/` зелёные. Страницу MCP в приложении не смотрели. Итог — в истории, «Ревью этапа 5 (2026-12-14)».
  Дальше — коммит по слову пользователя, затем этап 6.

## Ревью этапа 5

Ревью по пяти линзам (`/review`, все пять) на диапазон `335c3dfa..0aa306a2`. Красных флагов по правилам нет,
взаимоблокировок и гонок нет. Пользователь утвердил исправления по сведённому списку (пункты 1–21), бэклог
(пункты 16 и 22) и ответил на вопросы А–Д.

### Решения пользователя (2026-12-14)

- **А.** Вынести память закрытых имён из `Investigations` (`ClosedNames`). **Сделано.**
- **Б.** Выбор при открытии страницы MCP (если страницу открыли до первого расследования, выбраны «Находки»):
  **ничего не делать**.
- **В.** Заголовок пустого состояния «Нет расследований» (правило 22 `.ai/rules/ux.md` такие запрещает):
  **оставить**. Записать в правило 22 исключение для страницы MCP (решение пользователя 2026-12-14).
- **Г.** Копирование находки с клавиатуры: **да**, Cmd+C (на Windows и Linux — Ctrl+C) на находке в фокусе
  копирует её как кнопка «Копировать» (`findingCopy`), с той же галочкой.
- **Д.** `lastCalled` → `lastRun` (поле расследования и ключ ответа `list_investigations`): **да**. **Сделано.**

### Что уже сделано (не закоммичено, сборка не проверена)

- **17.** Модуль `mcp/session_status` удалён:
  - `SessionEnd` перенесён в `mcp/http_session`;
  - `SessionLog` стал `HeldLog` в `mcp/logs`;
  - все импорты переписаны.
- **18.** `LogServer`, `newLogServer`, `serverInstructions` вынесены из `mcp/log_session` в новый модуль
  `mcp/log_server`; цикл импортов `shared_work` ↔ `log_session` разорван. В `log_session` тестовые импорты — в
  `version (unittest)`.
- **19.** Новая `utils/iso_time.unixMsecs(SysTime)` с тестом (тест прошёл, `--module`). Ею пользуются:
  - `msecsOf` в `ui/mcp_window`;
  - `AppSession.mcpFindingsJson`;
  - `nowMs` в `ui/recent_files`.
- **А.** Новый модуль `mcp/closed_names`:
  - в нём `ClosedBy`, `ClosedName`, `maxClosedNames` и класс `ClosedNames` (`remember`, `forget`, `find`, `byUser`,
    `list`) со своим тестом (тест прошёл, `--module`);
  - `Investigations` держит его под своим замком и реэкспортирует `ClosedBy`, `ClosedName`, `maxClosedNames`
    (`public import`);
  - тексты для модели (`missing`, `userClosedText`) остались в `investigations`.
- **Д.** `lastCalled` → `lastRun` в `mcp/investigations` и `mcp/investigation_tools` (там и ключ JSON, и тесты).
  Поле документировано как «when its last program started».
- **21, частично.** Описания методов:
  - `Investigations.close`: закрытие пользователем останавливает программы;
  - `Investigations.check`: отмечает вызов, простой считается с этого момента.
- **20.** Значения по умолчанию, нужные только тестам, убраны:
  - `McpSession(..., RunningCalls calls, uint key)`: оба обязательны, тестовые вызовы передают ключ 1;
  - `Findings.add(..., string investigation, ClientInfo client, SysTime when)`: тесты передают
    `null, ClientInfo.init, SysTime.init`;
  - `CallJournal.started(key, tool, client, arguments, step, time)`: клиент третьим, как у `WorkJournal.started`,
    без умолчания; тесты переписаны;
  - `Caller` обязателен у `Investigations.create`, `check`, `closeLog` и `ScriptRunner.call`; в тестах добавлен
    `Caller.init`;
  - в тестах `server.d` добавлен импорт `Caller`.

  **Проверить сборкой:** последние правки (`check(…, Caller.init)`, `closeLog(…, Caller.init)` в тестах
  `investigations.d`, `ScriptRunner.call(…, Caller.init)` в тесте `run_script.d`, импорт в `server.d`) ещё не
  компилировались. Возможны другие места, где `create`, `check`, `closeLog` и `call` зовут без `Caller`.

### Что осталось

Нумерация — как в сведённом ревью; источник каждого пункта в скобках.

**Поведение (тесты сначала):**

1. **Журнал пересобирается на потоке окна при каждом изменении** (производительность, красный флаг). Пока страница
   видна, каждый старт и конец вызова любого клиента заново собирает и разбирает весь журнал: до 1000 вызовов с кодом
   до 16 КБ, D-часть до 82 мс на 17 МБ. Подпись каждого пункта списка (`itemLine`) проходит весь журнал.

   Сделать:
   - номер ревизии у `WorkJournal`;
   - страница просит журнал (`backend.mcpJournal`), только когда ревизия изменилась; ревизию дать в
     `mcpState`, например;
   - подписи пунктов считать за один проход по журналу.
3. **«Ждёт клиента до …» у результатов, которых уже нет** (архитектура). Журнал сам считает срок
   (`CallJournal`, `keptUntil = time + taskKeep`). `McpTasks` выбрасывает результат и раньше: вытеснение сверх
   `maxEnded` (`evictPastLimit`) и конец старой сессии. Сделать: `McpTasks` сообщает «результата больше нет» тем же
   путём, что и `onFetched` (наблюдатель `CallObserver`), и журнал ставит задаче состояние «удалено». Истечение по
   времени страница по-прежнему выводит из `keptUntil` (решение пользователя: без таймера).
4. **Замок логов держится до N × 5 с** (производительность). `InvestigationLogs.release` (`mcp/logs.d`) держит
   `_lock` и на каждый лог зовёт `letGo` → `StoreAccess.runOrLater`, а тот ждёт поток окна до 5 с. Всё это время
   ждут вызовы всех клиентов. Сделать: под замком только собрать удержания, `runOrLater`/`later` звать после него.
5. **Потоки закрытия из окна копятся до остановки сервера** (`McpServer.apart`, `_ending`). При следующем
   `apart` убирать потоки, которые уже не `isRunning`. Поправить пункт бэклога про `McpServer._ending`
   (`docs/backlog.md`, там ещё упомянут «End Session»).

**Страница MCP** (`resources/mcp-page.js`, `mcp-page-model.js`, `style.css`; JS-тесты в
`tests/js/mcp-page-model.test.mjs`; на чистый вид тесты не нужны):

2. **Видимость «Закрыть расследование» решает DOM-код без теста** (архитектура): `mcp-page.js`,
   `const open = item.info && !item.info.closing`. Перенести в модель `canClose(item)` с тестом; туда же
   `itemTitle` и `callKey` (правила).
6. **Перенос длинных имени и цели.** У `.mcp-detail-name` и `.mcp-detail-goal` нет `overflow-wrap: break-word`
   (правило 68: «never cut»), длинное имя может вытолкнуть кнопку закрытия.
7. **Курсор у «Копировать».** `.mcp-finding.unavailable { cursor: not-allowed }` наследуется кнопкой
   `.mcp-copy-finding`; дать кнопке свой курсор.
8. **Галочка «скопировано» — в состоянии страницы**, а не `classList`: перерисовка (`Element.patch`) снимает класс
   раньше 1,5 с. Например, `copiedId` с таймером в состоянии `McpPage`, рендер ставит класс по нему.
9. **Стрелки прокручивают список** `.mcp-items` к выбранному пункту.
10. **В подписи пункта время ожидания.** Подпись в списке «ждёт клиента» устаревает без перерисовки; дать в ней
    время: «ждёт клиента до 10:54» (как в `callText`).
11. **Порядок в тексте закрытия.** «закрыто: долго без вызовов в 10:41» → «закрыто в 10:41: долго без вызовов».
    Сейчас это шаблон `"{why} at {time}"` в `itemLine` (`mcp-page-model.js`); поменять шаблон, обновить
    `ru.json` (`node scripts/utils/i18n-extract.mjs`; в каталоге пишут «е», не «ё»).
12. **Размеры шрифта.** У `.mcp-clients` и `.mcp-finding-owner` `font-size: 0.9em` → `var(--font-small)`
    (правило 62).
- **Г.** Cmd+C на находке в фокусе: обработчик `keydown` на `.mcp-finding`, рядом с Enter. То же, что щелчок по
  `.mcp-copy-finding`: `copyText(findingCopy(...))`, галочка, при отказе — уведомление. Платформенное — через
  `platform.js`.
- **В.** Правило 22 в `.ai/rules/ux.md`: исключение — заголовок пустой страницы MCP «Нет расследований»
  (пользователь, 2026-12-14).
- **21, остальное:**
  - `WindowMcp.investigations()` и `journal()` (`ui/mcp_window.d`) — явные типы вместо `auto`
    (`Investigations`, `WorkJournal`);
  - `renderFindings(…, true/false)` → именованный параметр (`{ owners: true }`);
  - параметр `apart(void delegate() work)` в `McpServer` переименовать (путается с `_work`);
  - `closedText` в `mcp-page-model.js`: неизвестная причина не должна становиться «закрыто вами», нужен общий
    текст «закрыто».

**Тексты для модели и документы:**

14. **«Сессия» в текстах для модели.** Поля и логи теперь общие для сервера, а тексты говорят о сессии. Поправить,
    с тестами:
    - описания `list_investigations` («weight of all fields of the session») и `close_investigation` («fields of
      all investigations of the session share one limit»), `mcp/investigation_tools.d`;
    - `run_script`: «A file already open in the session», «The fields of all investigations of the session have one
      limit», `mcp/run_script.d`;
    - ошибки предела полей «the session keeps at most %s fields», «the session would keep %s fields»,
      `mcp/investigation_fields.d`.
15. **Комментарии и знания.**
    - «Сессия» в комментариях модулей и членов: `mcp/logs.d` (1, 8, 67, 69, 95), `store_access.d` (модуль,
      `StoreRefusal.stopping`, `_refused`), `user_tabs.d`, `id_history.d`, `attachment_files.d` (и параметр
      `session`), `log_info.d`, `run_script.d` (1, 52, 54, 378), `investigation_tools.d:27`, `McpFinding` в
      `ui/mcp_control.d` («A finding of an AI session»).
    - Сводка `CallObserver` в `running_calls.d`: «on the thread of the call», а `callBecameTask` приходит и с потока
      будильника, `taskFetched` — с потока запроса.
    - Комментарий модуля `resources/mcp-page.js`: «in a block under its name» → вызовы каждого создания разделены
      линией, без своего заголовка.
    - `.ai/knowledge/architecture.md`, утверждения, ставшие ложными:
      - «The tasks are those of the session: ending it (the user, …)»;
      - «`InvestigationFields`: the fields of all investigations of the session»;
      - «what the programs of a session keep between calls are its investigations»;
      - «`mcp/attachment_files` (a folder of the process and the session …)»;
      - «The logs of a session (`mcp/logs.InvestigationLogs`»;
      - «an AI session (`mcp/logs.InvestigationLogs`)».

      Плюс новые модули `mcp/log_server`, `mcp/closed_names`, `HeldLog` и `SessionEnd` на новых местах.
    - `.ai/rules/ux.md`, правило 64: «what is live (sessions, findings, …)» → расследования, находки, вызовы.
    - `docs/stories/mcp-stateless.md`: абзац «Ревью этапа 5 (2026-12-14)» — что нашли, что исправлено, решения А–Д.

**Бэклог** (`docs/backlog.md`, по-русски, с контекстом):

16. Добавить три пункта:
    - общий замок логов: вызовы разных клиентов ждут друг друга (5a, «замер при нескольких клиентах — позже»);
    - «лог перечитан» говорится раз на лог, а не на расследование (5a);
    - минус решения В: вызовы других клиентов вытесняют старые вызовы долгого расследования из журнала (1000).
22. Добавить:
    - длинные списки параметров и сгустки данных: `Findings.add` (расследование, клиент, время — «кто и когда»),
      `McpTasks.create` (пара обратных вызовов `cancel` и `fetched`), цепочка `RunningCalls.run` →
      `CallObserver.callStarted` → `WorkJournal.started` → `CallJournal.started` (tool, client, arguments, step);
    - находка знает расследование только по имени, а живёт дольше него (переживает перезапуск сервера); закрытие из
      окна идёт по имени. Вреда сейчас не видно;
    - находки на `LogServer`, а не на `SharedWork` (вопрос архитектуры);
    - `stat` файла каждой находки на потоке окна (`mcpFindingsJson`), до 1000 находок всех клиентов.

**Отклонено (не делать):**

- галочка вместо уведомления у вложений — решение пользователя;
- имена в списке режутся с конца — как было, полное имя в подсказке;
- выбор при открытии страницы (Б).

### Проверка в конце

```sh
node scripts/test.mjs --brief           # D, JS, контекст .ai/
node scripts/build.mjs --brief
node scripts/utils/mcp-smoke.mjs
node scripts/utils/i18n-extract.mjs     # 0 to translate
node scripts/utils/check-ai-context.mjs
```

Потом сказать пользователю, что сделано и что не проверено (страницу в приложении смотрит пользователь), и спросить
про коммит. Тема коммита: `mcp-stateless: …`, в конце сообщения `Co-Authored-By: …` той модели, что работает.

## Дальше по плану

Этап 6 истории (документы: `docs/stories/mcp.md`, `scripts.md`, `.ai/knowledge/architecture.md`,
`docs/mcp-debug.md`, `mcp-smoke.mjs` на обе версии протокола, `instructions` сервера, бэклог) и живая проверка
этапа 0 (настоящий клиент на протоколе 2026-07-28).

## Как работать с пользователем

- Отвечать по-русски. Код, комментарии и `.ai/` — по-английски; истории, бэклог и замеры — по-русски.
- План до кода: показать и ждать ясного «да», даже для небольших доработок. Ответ на вопросы — не разрешение на
  другие правки.
- **Не коммитить без просьбы пользователя.** Не пушить и не сливать без слова пользователя.
- Не запускать приложение и не делать снимков без просьбы. Мышью и клавиатурой по рабочему столу не управлять:
  щёлкает пользователь. Когда пользователь просит разобраться в приложении, есть `node scripts/utils/app.mjs`
  (своя копия, свои настройки; MCP копии — на своём порту через `--settings`).
- Тесты сначала: увидеть, что тест падает по нужной причине, потом код. Для чистого вида новых тестов не нужно.
- Значения «на пробу» — не решения: не записывать их как решения, спрашивать.
- Общее требование пользователя к интерфейсу записывать в `.ai/rules/ux.md`.
