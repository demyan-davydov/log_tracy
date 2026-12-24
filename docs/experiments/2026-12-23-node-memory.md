# Память узла дерева набора (2026-12-23)

## Вопрос

Программа `run_script` строит наборы лениво: каждый шаг — узел дерева (`log_algebra/record_node`). Запуск держит узлы
до конца: на них ссылаются таблицы `NodeUses` и `TreeCache`. Предел памяти программы (`valueBytes`) узлов почти не
видел: их считали по размеру объекта. Сколько памяти на самом деле уходит на узел?

## Условия

- Apple M1 Pro, ldc2, сборка тестов движка (отладочная), лог в памяти на 100 записей.
- На общий узел `all` строится N узлов `range`, каждый добавлен в `NodeUses`. Дальше у набора либо ничего не
  спрашивают, либо спрашивают первую запись, либо все (их две).
- Считается `GC.stats.usedSize` после `GC.collect`, до и после, на один узел. Сами номера записей входят, но их две
  на набор.
- Повтор: дописать тест из конца заметки в `engine/source/log_algebra/node_uses.d` и запустить
  `node scripts/test.mjs --filter log_algebra.node_uses.NodeMemory`.

## Данные

Байт на узел; два прогона дали одно и то же:

| Узлов | Не спрошен | Первая запись | Все записи |
|---|---|---|---|
| 20 000 | 877 | 1122 | 1122 |
| 50 000 | 893 | 1169 | 1169 |
| 100 000 | 872 | 1106 | 1106 |

## Вывод

Узел стоит 0,9–1,2 КБ, почти все это — таблицы, а не сам объект. `nodeBytes` в `log_script/script_api` — 1024 байта:
грубая оценка, для предела памяти ее хватает. Перемерить, если изменятся таблицы запуска или поля узла.

## Тест

```d
@("NodeMemory")
unittest
{
    import core.memory : GC;
    import domain.index.test_store : storeOf;
    import log_algebra.evaluation : TestEvaluation;
    import log_algebra.log_source : Direction;
    import log_algebra.tree_cache : TreeCache;
    import std.stdio : stderr;

    static size_t held()
    {
        GC.collect();
        return GC.stats.usedSize;
    }

    auto t = TestEvaluation([DocumentId(1): storeOf(100)]);
    auto source = t.evaluation.of(DocumentId(1), "x");
    const all = RecordNode.all(source.reading.log);
    Object[] alive; // of every round: what one frees would be taken off the next
    foreach (count; [20_000, 50_000, 100_000])
        foreach (asked; [0, 1, 2]) // nothing, its first record, all of it
        {
            auto uses = new NodeUses;
            auto cache = new TreeCache(uses);
            alive ~= [cast(Object) uses, cache];
            uses.addTree(all);
            const before = held();
            foreach (i; 0 .. count)
            {
                const node = RecordNode.range(all, i % 50, i % 50 + 2);
                uses.addTree(node);
                if (asked)
                    source.scanTree(node, cache, asked == 1 ? 1 : size_t.max, Direction.forward, "x");
            }
            stderr.writefln!"MEASURED %s nodes, asked %s: %s bytes a node"(count, asked, (held() - before) / count);
        }
}
```
