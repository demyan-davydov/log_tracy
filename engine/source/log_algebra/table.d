//! A small table of the record sets: what an aggregate gives (counts by group, the lengths of
//! blocks, a histogram). Its fields are named and typed; a cell may be a set, so that a
//! partition reads as `key | count | records`. Built row by row, immutable once built.
module log_algebra.table;

import log_algebra.computed_records : ComputedRecords;
import std.sumtype : SumType;

//! The type of the values of a field
enum CellType
{
    integer, //!< a number: long
    time, //!< a time on the common axis, nanoseconds: long
    duration, //!< nanoseconds: long
    text, //!< string
    records, //!< ComputedRecords
}

//! A field of a table: its name and the type of its values
struct Field
{
    string name;
    CellType type;
}

//! No value: a cell of any type may have none
struct NoValue
{
}

//! A cell of a table
alias Cell = SumType!(NoValue, long, string, ComputedRecords);

//! @brief A table: fields and rows of cells of their types, maybe a page of a longer list (total). Immutable: copies
//! share it
struct Table
{
    private immutable(Field)[] _fields;
    private immutable(Cell[])[] _rows;
    private size_t _total; // the rows of the list it is a page of; at most its own: none longer

    //! @returns the fields, in order
    immutable(Field)[] fields() const pure nothrow @nogc
    {
        return _fields;
    }

    //! @returns the index of the field named `name`, or -1
    ptrdiff_t fieldIndex(string name) const pure nothrow @nogc
    {
        foreach (i, ref field; _fields)
            if (field.name == name)
                return i;
        return -1;
    }

    //! @returns how many rows there are
    size_t rowCount() const pure nothrow @nogc
    {
        return _rows.length;
    }

    //! @returns the rows of the whole list it is a page of (topMessages with `from`): its own rows if it is no page
    size_t total() const pure nothrow @nogc
    {
        return _total > _rows.length ? _total : _rows.length;
    }

    //! @returns the row `row`, a cell a field
    immutable(Cell)[] row(size_t row) const pure nothrow @nogc
    {
        return _rows[row];
    }

    //! @returns the cell of the row `row` in the field `field`
    ref const(Cell) cell(size_t row, size_t field) const pure nothrow @nogc return
    {
        return _rows[row][field];
    }

    //! @returns the bytes of memory it holds: its fields and their names, its rows and their
    //!   cells, the text of a text cell and the numbers of a set (what a place that keeps values
    //!   counts)
    size_t bytes() const pure nothrow @nogc
    {
        import std.sumtype : match;

        size_t total = _fields.length * Field.sizeof + _rows.length * (immutable(Cell)[]).sizeof;
        foreach (ref field; _fields)
            total += field.name.length;
        foreach (row; _rows)
        {
            total += row.length * Cell.sizeof;
            foreach (ref cell; row)
                total += cell.match!((string s) => s.length, (ref const ComputedRecords set) => set.numbers.bytes,
                    _ => size_t(0));
        }
        return total;
    }
}

//! @brief Calls `visit` with the set of each cell of a field of sets, row by row
void eachSet(const Table table, scope void delegate(ref const ComputedRecords set) visit)
{
    import std.sumtype : match;

    foreach (i; 0 .. table.rowCount)
        foreach (ref cell; table.row(i))
            cell.match!((ref const ComputedRecords set) => visit(set), (ref const _) {});
}

//! @returns `table` with the set of each cell of a field of sets made by `make` of it, the other
//!   cells as they were; `table` itself (its rows shared) if it has no field of sets
Table withSets(const Table table, scope ComputedRecords delegate(ref const ComputedRecords set) make)
{
    import std.algorithm.searching : any;
    import std.sumtype : match;

    if (!table.fields.any!(f => f.type == CellType.records))
        return Table(table._fields, table._rows, table._total);
    auto builder = TableBuilder(table.fields);
    foreach (i; 0 .. table.rowCount)
    {
        auto row = new immutable(Cell)[](0);
        row.reserve(table.fields.length);
        foreach (ref cell; table.row(i))
            row ~= cell.match!((ref const ComputedRecords set) => immutable Cell(make(set)), (ref const _) => cell);
        builder.addRow(row);
    }
    return builder.build(table._total);
}

//! @brief Builds a table row by row
struct TableBuilder
{
    private immutable(Field)[] _fields;
    private immutable(Cell[])[] _rows;

    //! @throws CoreException (internal) if two fields have one name
    this(immutable(Field)[] fields)
    {
        foreach (i, ref field; fields)
            foreach (ref before; fields[0 .. i])
                if (before.name == field.name)
                    throw fault("two fields of a table are named " ~ field.name);
        _fields = fields;
    }

    //! @brief Adds a row of a cell per field, each of the field's type or NoValue
    //! @throws CoreException (internal) if it is not
    void addRow(Cell[] cells)
    {
        check(cells);
        _rows ~= cells.idup;
    }

    //! @brief Adds a row of cells not to be changed (of another table): not copied; ditto
    void addRow(immutable(Cell)[] cells)
    {
        check(cells);
        _rows ~= cells;
    }

    // Whether `cells` are a row of the fields
    private void check(const(Cell)[] cells) const
    {
        import std.format : format;
        import std.sumtype : match;

        if (cells.length != _fields.length)
            throw fault(format!"a row of %s cells in a table of %s fields"(cells.length, _fields.length));
        foreach (i, ref cell; cells)
        {
            const type = _fields[i].type;
            const fits = cell.match!(
                (NoValue _) => true,
                (long _) => type == CellType.integer || type == CellType.time || type == CellType.duration,
                (string _) => type == CellType.text,
                (ref const ComputedRecords _) => type == CellType.records);
            if (!fits)
                throw fault(format!"a cell of the wrong type in the field %s (%s)"(_fields[i].name, type));
        }
    }

    //! @returns the table; the builder is left empty
    //! @param total - the rows of the list it is a page of (Table.total); below its own rows: none longer
    Table build(size_t total = 0) pure nothrow
    {
        auto table = Table(_fields, _rows, total);
        _rows = null;
        return table;
    }
}

private Exception fault(string message)
{
    import log_algebra.core_error : internalFault;

    return internalFault("table", message);
}

version (unittest)
{
    import log_algebra.core_error : CoreErrorKind, CoreException;

    private immutable Field[] testFields = [Field("ecu", CellType.text), Field("count", CellType.integer),
        Field("records", CellType.records)];

    private CoreErrorKind errorOf(lazy void action)
    {
        import std.exception : collectException;

        auto e = collectException!CoreException(action());
        assert(e !is null, "no error");
        return e.error.kind;
    }
}

@("TableBuilder: rows of cells of the types of the fields, read by row and field")
unittest
{
    import std.sumtype : match;

    auto builder = TableBuilder(testFields);
    builder.addRow([Cell("ECU1"), Cell(3L), Cell(ComputedRecords.init)]);
    builder.addRow([Cell("ECU2"), Cell(NoValue()), Cell(NoValue())]);
    const table = builder.build();
    assert(table.rowCount == 2);
    assert(table.fields == testFields);
    assert(table.fieldIndex("count") == 1 && table.fieldIndex("nope") == -1);
    assert(table.cell(0, 0).match!((string s) => s == "ECU1", _ => false));
    assert(table.cell(0, 1).match!((long n) => n == 3, _ => false));
    assert(table.cell(1, 1).match!((NoValue _) => true, _ => false), "a cell may have no value");
    assert(builder.build().rowCount == 0, "the builder is left empty");
}

@("Table.total: its own rows, or those of the list it is a page of; kept by withSets")
unittest
{
    auto builder = TableBuilder(testFields);
    builder.addRow([Cell("ECU1"), Cell(3L), Cell(ComputedRecords.init)]);
    builder.addRow([Cell("ECU2"), Cell(4L), Cell(ComputedRecords.init)]);
    auto rows = builder.build(); // a builder is left empty: the rows taken again for the page
    assert(rows.total == 2, "no page: its own rows");
    foreach (i; 0 .. rows.rowCount)
        builder.addRow(rows.row(i));
    const page = builder.build(7);
    assert(page.rowCount == 2 && page.total == 7, "a page of 7 rows");
    assert(withSets(page, (ref const ComputedRecords set) => ComputedRecords(set.reading, set.numbers)).total == 7, "the same page, its sets made anew");
    foreach (i; 0 .. rows.rowCount)
        builder.addRow(rows.row(i));
    assert(builder.build(1).total == 2, "a total below its rows is none");
}

@("TableBuilder: a cell of another type, a row of another length or a name twice is a fault")
unittest
{
    auto builder = TableBuilder(testFields);
    assert(errorOf(builder.addRow([Cell(1L), Cell(3L), Cell(NoValue())])) == CoreErrorKind.internal);
    assert(errorOf(builder.addRow([Cell("x"), Cell(3L)])) == CoreErrorKind.internal);
    assert(errorOf(TableBuilder([Field("a", CellType.text), Field("a", CellType.integer)])) == CoreErrorKind.internal);
}

@("Table.bytes: its fields, its rows and their cells, the text of a cell and the numbers of a set")
unittest
{
    import log_algebra.log_ref : LogReading, LogRef;
    import log_algebra.numbers : RecordNumbers;
    import domain.document_id : DocumentId;

    const empty = TableBuilder(testFields).build();
    const none = empty.bytes;
    assert(none >= testFields.length * Field.sizeof + "ecu".length + "count".length + "records".length);
    auto builder = TableBuilder(testFields);
    const set = ComputedRecords(LogReading(LogRef(DocumentId(1), 1), 10), RecordNumbers.of([1, 2, 3]));
    builder.addRow([Cell("ECU12"), Cell(3L), Cell(set)]);
    const one = builder.build();
    assert(one.bytes == none + (immutable(Cell)[]).sizeof + 3 * Cell.sizeof + "ECU12".length + set.numbers.bytes);
}

@("Table.row: a row as it is; TableBuilder.addRow of a row of another table, its cells not copied")
unittest
{
    auto builder = TableBuilder(testFields);
    builder.addRow([Cell("ECU1"), Cell(3L), Cell(NoValue())]);
    const table = builder.build();
    auto again = TableBuilder(testFields);
    again.addRow(table.row(0));
    const copy = again.build();
    assert(copy.row(0) is table.row(0), "the same cells");
    assert(errorOf(again.addRow(table.row(0)[0 .. 2])) == CoreErrorKind.internal, "checked as any row");
}

@("eachSet: the set of each cell of a field of sets, row by row; a cell of no value none")
unittest
{
    import log_algebra.log_ref : LogReading, LogRef;
    import log_algebra.numbers : RecordNumbers;
    import domain.document_id : DocumentId;

    const reading = LogReading(LogRef(DocumentId(1), 1), 10);
    auto builder = TableBuilder(testFields);
    builder.addRow([Cell("ECU1"), Cell(2L), Cell(ComputedRecords(reading, RecordNumbers.of([1, 4])))]);
    builder.addRow([Cell("ECU2"), Cell(0L), Cell(NoValue())]);
    builder.addRow([Cell("ECU3"), Cell(1L), Cell(ComputedRecords(reading, RecordNumbers.of([7])))]);
    uint[][] seen;
    eachSet(builder.build(), (ref const ComputedRecords set) { seen ~= set.numbers.array.dup; });
    assert(seen == [[1, 4], [7]]);
}

@("withSets: each set made anew, the other cells as they were; a table of no sets shared as it is")
unittest
{
    import domain.document_id : DocumentId;
    import log_algebra.log_ref : LogReading, LogRef;
    import log_algebra.numbers : RecordNumbers;
    import std.sumtype : match;

    const reading = LogReading(LogRef(DocumentId(1), 1), 10);
    auto builder = TableBuilder(testFields);
    builder.addRow([Cell("ECU1"), Cell(2L), Cell(ComputedRecords(reading, RecordNumbers.of([1, 4])))]);
    builder.addRow([Cell("ECU2"), Cell(0L), Cell(NoValue())]);
    const made = withSets(builder.build(), (ref const ComputedRecords set) => ComputedRecords(set.reading,
        set.numbers.cut(2, 10)));
    assert(made.rowCount == 2 && made.cell(0, 0).match!((string s) => s == "ECU1", _ => false));
    assert(made.cell(0, 2).match!((const ComputedRecords r) => r.numbers.array == [4], _ => false));
    assert(made.cell(1, 2).match!((NoValue _) => true, _ => false));
    auto plain = TableBuilder([Field("ecu", CellType.text)]);
    plain.addRow([Cell("ECU1")]);
    const values = plain.build();
    bool called;
    const same = withSets(values, (ref const ComputedRecords set) {
        called = true;
        return ComputedRecords(set.reading, set.numbers);
    });
    assert(!called && same.row(0).ptr is values.row(0).ptr, "its rows shared");
}

@("Cell: a set of records the largest of its kinds, no more: a table of many rows stays small")
unittest
{
    import log_algebra.computed_records : ComputedRecords;

    // Only the other kinds are held here: how large a set of records may be is not said. A cell of 224 bytes made a
    // histogram of 233 rows 104 KB
    assert(Cell.sizeof <= ComputedRecords.sizeof + 16, "no kind larger than a set of records");
}
