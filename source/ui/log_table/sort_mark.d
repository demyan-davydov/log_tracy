//! Whether the log table is sorted by a column, as its title shows it (`SortMark`): the table keeps the marks by the ids of its columns
//! (`LogTable.showOrder`, by ui/log_table/order_marks), the text columns draw them over their titles (`TextColumn.drawOverTitle`). A
//! mark only shows: it sorts nothing.
module ui.log_table.sort_mark;

/// Whether the table is sorted by a column: a corner at the top right of its title; nothing while sorting
enum SortMark : ubyte
{
    none,
    sorted, /// the table is sorted by the column
    sorting, /// a sort by the column is going on (asked, waiting or running): by time, or back to the order of the file
}
