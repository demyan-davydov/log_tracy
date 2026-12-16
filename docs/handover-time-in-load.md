# Передача задачи: сводка времени во время загрузки (2026-12-16)

Документ для того, кто продолжает работу. Прочитать по порядку:

1. `AGENTS.md`, `.ai/rules/INDEX.md` и правила затронутых областей.
2. В `.ai/knowledge/architecture.md` — проход индекса (`LogIndex.runPass`, стадии, `partOf`, `followRecords`),
   сводку времени (`time_summary`, `time_scan`, `LogIndex.wantTimes`, стадия сводки времени), `TimedFormat`.
3. `docs/handover-time-sort.md` — сортировка по времени, ради которой сводка нужна каждому файлу.
4. `docs/experiments/2026-12-16-time-in-load.md` — замер, на котором стоит выбор.
5. Этот документ целиком.

## Как работать с пользователем

- Отвечать по-русски. План до кода: показать, дождаться «да»; так же после каждого отчета ревьюеров.
- Не коммитить без просьбы; не пушить и не сливать без слова пользователя.
- Не запускать приложение и не делать скриншотов без просьбы; мышью и клавиатурой не управлять.
- Пробные значения (`followRecords`, размер блока сводки, `summaryTail`) — пробы, не решения.
- Ревью — агентами по линзам на модели Opus.

## Где работа

- Ветка `time-sort` (не запушена). Хвосты 2в закоммичены (938a1930). Код этой задачи — на `time-sort` (решение
  пользователя 2026-12-16), до этапа 2г: 2г (рост файла при сортировке) встает на новое устройство проходов и берет
  сводку новых записей из прохода, который их загрузил (проверка «пачка не раньше максимума», серии новой пачки по
  блокам).
- Сделано (2026-12-16, не закоммичено): замер (`docs/experiments/2026-12-16-time-in-load.md`), этот план; часть 1
  (короткие читатели, числа — в эксперименте) и часть 2 (сводка — последняя стадия прохода, без своего прохода,
  `TimeSummaryGrown`), тесты зеленые. Решение пользователя после части 1: logcat оставить как есть (контракт
  `timeOfText` не менять), опись остальных текстовых форматов не делалась. Раздел `docs/performance.md` с числами есть. Ревью по пяти
  линзам сделано и внесено (2026-12-16): `TimeSummaryWanted` убран (сводку держит хранилище любого файла с колонкой
  времени), событие — `TimeSummaryChanged` (`PassFinished.timesChanged`), тесты отмены — на `GatedTimes`
  (`domain/index/test_store`), тест детектора logcat, стенд — `scripts/utils/bench_load_times.d`
  (`bench --bench load-times`), хвосты — в `docs/backlog.md`. Страховочные тесты (проходят и до правки, по
  замыслу): выборки logcat в `formats/registry`, `Records.timeOf` против `decode`, `readUsualTime`, быстрый путь
  `dltTimeOf` (проверен поломкой), детектор logcat (проверен на коде до правки). Остальные тесты написаны вместе с
  кодом, их падение до кода не видели. Не сделано: проверка пользователем на файле 15 ГБ.

## Как сейчас

- Загрузка (`LogIndex.scanOffsets` → `RecordStore.findRecords` + `append`) идет на рабочем потоке и времени не
  читает. Порциями (`followRecords`, 262 144 записи) — только если за ней следует стадия (фильтр, поиск, якоря:
  `partOf`), иначе весь файл за раз.
- Сводку просит `LogDocument.wantSummaryOfLoad` по концу загрузки файла (не потока), а также File Info
  (`wantTimeSummary`) и аренда MCP. Строит ее проход только сводки (`timesPassNext` → `_timesOnlyPass`,
  `PassKind.times`): `buildTimes` → `foldTimeBlocks` на пуле по полным блокам, блок под мьютексом. Опрос
  растущего файла его прерывает, если сортировка его не ждет (`sortWaitsForSummary`).
- Цена (замер, горячий файл): проход сводки — 16 мс на DLT 1 ГБ, 52–54 мс на logcat 512 МБ (9 потоков). На
  15 ГБ пользователь видел ~10 с: по всей видимости, второе чтение файла с диска (15 ГБ не держатся в page
  cache), не измерено.
- Почему сводка не в загрузке: `docs/performance.md` (2026-11-23) — время в загрузке стоило DLT +23 %, logcat в
  3,6–4 раза. Замер 2026-12-16: дорог не сам доступ ко времени, а читатели — `TimedFormat.timeOf` у logcat
  разбирает всю строку (`parse`: pid, tid, уровень, тег) после повторного поиска ее конца (`timeIn` →
  `firstLineEnd`); у DLT `dltTimeOf` ищет заголовки сообщения. Короткие читатели на стенде: DLT +25 мс вместо
  +89 мс на 8,9 млн записей, logcat +39 мс вместо +383 мс.

## Решения пользователя (2026-12-16)

- Вариант **Б + короткие читатели**: сводка строится стадией прохода следом за загрузкой, порциями, пока страницы
  в кэше; читатели времени форматов — короткие, за тем же `TimedFormat.timeOf`.
- Правки ревью архитектуры и ясности внести все, проход только сводки убрать (ответ на предложение после ревью);
  уточнения второго ревью — тоже все.
- Отклонено: А — время в самом разборе загрузки (`findRecords` кладет время в пачку, как метки): один поток,
  +15 % / +40 % на стенде, новая обязанность всех форматов со временем, сопоставление частей DLT с записями.
- Отклонено раньше (`docs/backlog.md`): сортировка, строящая блоки сводки сама.
- Раньше решено и остается: сводка — у каждого файла, не у потока; сортировка ждет ее конца
  (`LogIndex.orderWaitsForTimes`); очереди сводок разных вкладок нет.

## План (после двух ревью архитектуры и ясности на Opus, 2026-12-16)

### Часть 1. Короткие читатели времени

Контракт `TimedFormat.timeOf` не меняется (`log_core/log_format.d`, `interface TimedFormat`): ни сигнатура, ни
смысл — время записи ровно такое, какое дает `decode`, и ровно тем записям, которым `decode` его дает. Меняются
только тела.

1. **Тесты контракта сначала** — сетка под правку тел, проходят и до нее. Записи строятся в тесте
   (`formats/dlt/testing_utils`, генератор `formats/generator`, строки руками: правильные и сломанные — время
   есть, остального нет; обрезанная строка; UTF-16); `test_data/` не читается (`.ai/rules/tests.md`).
   - В `formats/registry` (рядом с тестом «every format ...»): у каждого формата со временем `timeOf` по смещению
     записи и `decode` той же записи согласны — есть ли время, его значение, `TimeKind`.
   - В `domain/index` (тесты могут брать форматы): `Records.timeOf` против `Records.decode` на `RecordStore` для
     каждого формата со временем, со склеенными сообщениями (части DLT, сборка pcap): `Records.timeOf` дает
     формату склеенные данные (`dataOf(record, joined)`), чего тест по смещениям не видит.
2. **DLT** (`formats/dlt/parser.d`, `dltTimeOf`): быстрый путь — заголовок хранения версии 1 и сообщение не
   версии 2: время заголовка хранения без `findHeaders`. Сначала доказать, что у записи, которую нашел
   `DltFormat.scanRecords`, стандартный заголовок всегда читается; доказанное записать в `@param data`
   `dltTimeOf` (там уже «sound: its length covers its headers») и тестом с этим именем. Не доказывается —
   оставить дешевую проверку длины стандартного заголовка. Тест «a cut standard header: no record»
   (`formats/dlt/parser.d`) остается при проверке длины или заменяется тестом доказанного правила. «Не версия 2»
   по-прежнему читает первый байт стандартного заголовка. Версия 2 — прежним путем.
3. **logcat** (`formats/logcat.d`), только вариант threadtime: у brief нет ни времени, ни tid, ни головы перед
   тегом (`Brief, // no time, no thread`; колонки без Time, сводки нет) — его разбор не меняется, его
   `timeOfText` времени не дает. `parseThreadtime` делится на чтение головы строки (`readThreadtimeHead` →
   `ThreadtimeHead { timeNs, timeKind, pid, tid, level, tagAt }`) и `splitTag`. `parse` = голова + `splitTag` с
   построением тега и сообщения; `timeOfText` = голова + та же проверка тега, без построения. Голова всегда
   читает pid, tid и уровень: иначе строка, которую `decode` отдает простым текстом (без времени), получила бы
   время. Замеру оставлены только `toEpochNs` и сообщение. Правила строки — в одном месте, флагов режима нет.
   Третий вызывающий — `LogcatDetector.detect` (`parseThreadtime`, `parseBrief`): его правило принятия строки не
   меняется; тест определения формата на сломанных строках. Кэша начала дня нет: `timeOf` const и зовется из
   многих потоков; если `toEpochNs` заметен — более дешевый перевод даты.
4. **Текстовые форматы, общий путь** (`log_core/text/text_format.d`, `timeIn`): `timeOfText` по-прежнему
   получает первую строку записи (`@param line` не меняется). Если `firstLineEnd` заметен — меняется только
   `timeIn`, например ищет конец строки быстрее; интерфейс не трогается.
5. **Остальные форматы со временем** (syslog, dmesg, access log, plain text, candump, Vector ASC, pcap): опись —
   какой `timeOfText` / `timeOf` разбирает больше времени; короткий путь только там, где замер показывает
   выигрыш.
6. Комментарии, которые станут неверны: `timeOfText` в `text_format.d` («read by the same parsing of the line»),
   `LogcatFormat.parse` («decodeText and timeOfText read it alike»), `dltTimeOf` («by the headers alone»).
7. Замер каждого читателя до и после (стенд, см. «Открытые вопросы»).

### Часть 2. Сводка следом за загрузкой (Б), без прохода только сводки

**Одно правило:** у лога с годной сводкой (попрошена, формат со временем, не поток — решает `RecordStore`) сводку
строит проход видов — последней стадией каждой итерации, по всем полным блокам, которые отстают. Своего прохода
у сводки нет. Правило записывается в `//!` комментарий `LogIndex.runPass` (сейчас там «only in a pass none of
them has anything to do in»); комментарии модулей `record_store`, `time_summary`, `time_scan`, `time_search`
ссылаются на него, а не пересказывают.

1. **Просьба — с конструктором, и решает ее хранилище.** Конструктор `LogIndex` сам запускает первый проход
   загрузки, поэтому просьба после него опаздывает (`askTimes` откладывает ее до конца прохода, и загрузка шла
   бы без сводки). Просьба — входом конструктора `LogIndex`, который передает ее `RecordStore` (поле
   `TimeSummaryOptions`, которые `LogIndex` и так передает, или перечисление — выбрать при коде, не голый bool).
   Не попросили — хранилище не создает `TimeSummary` (как сейчас для потока, `record_store.d`, конструктор).
   Правило «не поток» остается только в хранилище: `LogDocument` просит для любого лога
   (`log_document.d`, `_index = LogIndex(source, format, _events, ...)`). В `LogIndex` флага нет: `timesBehind` —
   `_store.timesBehind`, `orderWaitsForTimes` без `_timesWanted`. `@param times` у `LogIndex.this` («(wantTimes)»)
   переписать. Уходят `LogIndex.wantTimes`, `_timesWanted` индекса и документа, `askTimes`, `wantSummaryOfLoad` и
   его вызов из `finish`. Тест `record_store.d` «unasked ... exists && length 0» меняет смысл: без просьбы
   сводки нет.
2. **`Document.wantTimeSummary` уходит** вместе с вызовами (File Info — `AppSession.timeRangeJson`; MCP — аренда в
   `mcp/logs.d`) и пустым документом (`document_store.d`): каждый файл просит сводку сам, у потока ее нет.
   `InvestigationLogs.describe` (`mcp/logs.d`) без нее — копия `info`: убрать, `LogDescriber`
   (`mcp/script_logs.d`) зовет `info`; комментарии рядом поправить. Упоминание в `architecture.md` тоже.
3. **Стадия сводки в `LogIndex.pass`** — последней в итерации, после поиска, так что концы загрузки и фильтра
   говорятся, как сейчас, до нее: `if (timesBehind)` строит все полные блоки, которые отстают (`buildTimes`, как
   сейчас). Верхней границы не нужно: при годной сводке загрузка всегда идет порциями (`summaryFollowsLoad`
   истинно, пока сводка годна), так что отстает не больше одной порции; целого файла за раз не бывает.
   `worked` стадия не ставит: она последняя и строит все, чего ей ждать, так что следующей итерации от нее
   нечего делать. В комментарии цикла: «каждая стадия ставит worked, когда сдвинулось то, что она покрывает;
   сводка, последняя, строит все свои блоки». Проход порядка в `pass()` не заходит — сводку не строит.
4. **Загрузка порциями ради сводки** (`partOf`): отдельное условие со своим именем (например
   `summaryFollowsLoad`): сводка хранилища годна (`RecordStore.timesUsable`, новое: попрошена, формат со временем,
   не поток, еще растет; то же, что `Records.timeBlocks.exists` у годной). В комментарии — зачем: страницы порции еще в кэше, а не «стадии после нее
   получают строки». Порция — `followRecords` (проба; 262 144 записи ≈ 30 МБ DLT).
5. **Проход только сводки уходит**: `_timesOnlyPass`, `buildsTimesOnly`, `timesPassNext` (сводка остается в
   `behind()`), `PassKind.times` документа, `PassNow.times`, `OrderStep.Kind.cancelTimes`,
   `OrderWait.timeSummary` с `waitsFor: "timeSummary"` в JSON (`ui/order_json`) и текст полосы «ожидание
   сводки времени» (`resources/time-sort.js`, ru и en, переводы), `sortWaitsForSummary` целиком (от нее
   остаются только ее вызовы в `timeSortState` и `pollSource`, оба уходят) и прерывание прохода опросом
   (`pollSource`), `pollDue && timesPassNext` в старте прохода. Почему можно: рост файла всегда идет проходом видов (`viewsBehind` видит новый хвост); после отмены
   остается не больше порции, ее строит следующий проход; поздних просьб у файла нет. Отстающая сводка без
   отстающих видов — обычный проход: одна стадия сводки, без операций, как тихий проход опроса.
6. **Сортировка ждет сводку** (`LogIndex.orderWaitsForTimes`, `runPass`: проход порядка после сводки, до записей,
   загруженных к просьбе) — как сейчас. Сортировку предлагают только после конца загрузки
   (`TimeSortUnavailable.loading` до `_loadCompleted`); сортировка ждет между концом загрузки и концом ее
   прохода (сводка последней порции) и во время проходов роста файла. Полоса тогда — «ожидание»
   (`OrderWait.otherPass`), несколько миллисекунд. Комментарии, которые это теперь покрывают:
   `OrderWait.otherPass` (`document.d`: «of the file read further, of an anchor» — и сводки),
   `OrderChangePhase.waitsForViews` и `PassNow.views` (`time_sort_run.d`: проход без операции пользователя, с
   одной сводкой, — тоже `views`).
7. **File Info и меню узнают о сводке.** Сейчас только проход сводки публикует `TimeSummaryPassEnded`
   (`document.d`), по нему File Info обновляется (`app_session.d`). Конец загрузки говорится раньше сводки
   последней порции, а хвост без блоков (до `followRecords`) больше `summaryTail` (65 536): `timeFactsOf` и
   `timeOrderOf` идут по выборке. Новое событие `TimeSummaryGrown` (вместо `TimeSummaryPassEnded`). Факт —
   индекса: рабочий поток ставит в `PassFinished` поле (например `timesGrew`): сводка выросла за проход или
   перестала быть годной (`appendTimeBlock` false — тогда File Info не должен держать диапазон по блокам,
   которых `timeBlocks` больше не дает), как бы проход ни кончился. `LogDocument.passFinished` публикует
   событие по нему, до ветки прохода порядка (тот сводку не строит, поле у него ложно). `//!` комментарий
   события: «раз за проход, в его конце, если блоки сводки выросли или она стала негодной». Событие — в
   `ForwardedDocumentEvents` (`document_store.d`). Меню опрашивает `timeSortState` само.
8. **Растущий файл:** проход новых байтов строит их полные блоки; хвост меньше блока — как сейчас
   (`summaryTail`). **Поток:** сводки нет. **Потерянный источник, сводка, которая не растет:** как сейчас
   (`enforceSourceAvailable` в `buildTimes`, `appendTimeBlock` false). **Отмена:** `ctx.cancelled` между
   блоками, как у фильтра; добавленные блоки остаются. **Формат:** другой формат — только переоткрытием
   (`ReopenWanted.formatTold`), новый индекс и сводка с нуля; тот же формат с другим декодированием
   (`LogIndex.replaceFormat`, описания) оставляет записи и их сводку — времена не меняются (assert в
   `RecordStore.replaceFormat`: те же факты времени).

Тесты сначала (упасть до кода по нужной причине):
- `LogIndex`: индекс, созданный с просьбой сводки, — к концу первого прохода сводка покрывает полные блоки, и
  других проходов нет; загрузка идет порциями, когда за ней следует одна сводка (`partOf`), и целиком у потока и
  у формата без времени; рост файла — новые блоки в том же проходе; отмена посреди — следующий проход догоняет;
  сводка, которая не растет, не крутит цикл прохода.
- `RecordStore`: без просьбы сводки нет; с просьбой у потока ее нет; `timesUsable`.
- `LogDocument`: у файла сводка с открытия, у потока нет; `TimeSummaryGrown` после прохода загрузки;
  порядок, сказанный по сводке после конца загрузки (`alreadyByTime`); сортировка, попрошенная после конца
  загрузки, пока ее проход еще идет, ждет и сортирует (или кончается `inOrder`).
- JS: полоса без текста ожидания сводки.
- logcat: определение формата на сломанных строках то же, что до правки.
- Пересмотреть существующие тесты прохода только сводки (по именам): `LogIndex.wantTimes: once asked, a pass of
  its own builds the summary after the load, and as the log grows`; `LogIndex.wantTimes: a summary that can't
  grow stops being built, the pass doesn't fail`; `LogIndex.wantOrder: by time, the time summary asked goes
  first, ...`; `LogIndex.wantOrder: by time, a time summary that went back already holds the order back no
  more`; `LogDocument: the time summary of a file is built by a pass of its own after the load, ...`;
  `LogDocument: the time summary of a file is built after its load, its order told; ...`;
  `LogDocument.startTimeSort: asked while the time summary is built after the load, it waits for it, ...`;
  `LogDocument.cancelTimeSort: a sort that waits for the time summary is dropped, ...`; `LogDocument: a poll due
  while a sort waits for the time summary lets the pass of the summary go on`; три теста
  `LogDocument.wantTimeSummary: ...`; `LogDocument.startTimeSort: a log in order already, told by its time
  summary after the load: ...` (поведение остается, проверить имя и время); тест сессии, публикующий
  `TimeSummaryPassEnded`; `AppSession.timeRangeJson: ... the time summary is asked for` и подделка документа с
  `timesWanted` / `wantTimeSummary` (`app_session.d`); проверки `PassNow.times` и `cancelTimes` в тесте
  `OrderRequest` (`time_sort_run.d`). Тесты с `GatedTimes` (`log_document.d`): проход видов теперь тоже читает
  время (стадия сводки) — тест, который держит задвижку и растит лог на полный блок, повесит проход видов, а не
  проход порядка; пересмотреть. Какие проверяют поведение, которое остается (рост, сводка, которая не растет,
  сортировка после сводки), — переписать; какие проверяют только отдельный проход — удалить.

### Замер после

- Стенд частей 1 и 2 на DLT 1 ГБ и logcat 512 МБ: загрузка без сводки, загрузка со сводкой следом (до и после
  коротких читателей), проход сводки.
- `bench --bench index --against master` (`scripts/utils/bench_index.d`): сейчас индекс там создается без
  сводки — включить ее через `__traits`, как там уже сделано для проходов: на `master` — загрузка, `wantTimes` и
  проход сводки; здесь — загрузка со сводкой. Иначе сравнение ее не увидит.
- Проверка пользователем на файле 15 ГБ: когда File Info говорит порядок и когда меню сортировки становится
  неактивным у лога по порядку — против ~10 с сейчас.

### Документы

- `.ai/knowledge/architecture.md`: раздел сводки времени («only in a pass started with nothing else behind»,
  `wantSummaryOfLoad`, «a pass of its own after each load of new bytes», `wantTimeSummary`), описание `runPass`
  («a part at a time while another follows»), `TimeSummaryGrown`, короткие читатели и тесты контракта
  `TimedFormat`, состояния полосы сортировки.
- Комментарии кода, которые станут неверны: `followRecords`, `partOf` и его тест («nothing follows»),
  комментарий в `runPass` о проходе, который не строит сводку, стадия сводки, `OrderRequest` и `OrderStep`
  (`time_sort_run.d`), `OrderWait.otherPass`, `OrderChangePhase.waitsForViews`, `PassNow.views`, `pollSource`,
  `TimeSummaryPassEnded`; комментарии модулей `record_store.d`, `time_summary.d`, `time_scan.d` («on request»,
  «a stage of its own»); `time_search.d`: о сводке «built later, by a pass of its own», «a pass catches up, once
  asked: Document.wantTimeSummary», «LogDocument.wantSummaryOfLoad», комментарий `summaryTail` («a pass builds
  it later»); `AppSession.timeRangeJson` («Asks for the time summary ... onFileInfoChanged tells each pass of
  it»).
- `.ai/knowledge/ui.md`: полоса сортировки без «ожидания сводки времени».
- `docs/performance.md`: раздел о сводке в загрузке с числами замера.
- `docs/backlog.md`: «Очередь сводок разных вкладок» — пересмотреть (сводка теперь идет с загрузкой: диск делят
  загрузки, а не отдельные проходы); «Растущий файл при ожидании сводки» — уходит вместе с текстом полосы;
  в «Сводка времени: что осталось» — строка «строится по запросу отдельным проходом индекса
  (`LogIndex.wantTimes`...)» и пункт о проходе сводки, остановленном опросом (`LogDocument.pollSource`), —
  уходят вместе с ним.
- `docs/handover-time-sort.md`: строка-ссылка на этот документ — когда хвосты 2в закоммичены.

## Открытые вопросы пользователю

- Порядок частей: сначала короткие читатели (выигрыш и сортировке, и нынешнему проходу), потом Б — или вместе.
- Полоса сортировки теряет текст «Сортировка по времени: ожидание сводки времени» (решение пользователя
  2026-12-16): ожидание станет общим «ожидание» и коротким.
