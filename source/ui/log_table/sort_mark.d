//! Whether the log table is sorted by a column, as its title shows it (`SortMark`): the table keeps the marks by the ids of its columns
//! (`LogTable.setSortMark`), the text columns draw them over their titles (`TextColumn.drawOverTitle`). A mark only shows: it sorts nothing.
module ui.log_table.sort_mark;

/// Whether the table is sorted by a column: a circle on the bottom edge of its title, its lower part over the rows; an ellipsis while
/// sorting
enum SortMark : ubyte
{
    none,
    sorted, /// the table is sorted by the column
    sorting, /// a sort by the column is going on
}
