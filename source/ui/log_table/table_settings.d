//! What the application's settings say of every log table (`TableSettings`): one value goes from the window, which keeps it
//! (`LogTables`), to the tables there are and to those made later, and on to their columns. A setting of the log tables that is not
//! of their look (fonts, colors, spacing: ui/log_table/log_look) is a field here and nothing on the way.
module ui.log_table.table_settings;

import utils.date_order : DateOrder;

/// The settings of the log tables, as they are until the application says otherwise
struct TableSettings
{
    bool wrapPayload = true; /// the Payload wraps, else every row is one line high, the Payload cut where its cell ends
    bool payloadSyntax = true; /// the numbers, strings, keys... of the Payload told apart by color (ui/log_table/log_syntax), else all in one ink
    DateOrder dateOrder; /// of the dates of the columns of time
}

@("TableSettings: the Payload wraps and its parts are told apart unless the settings say otherwise")
unittest
{
    assert(TableSettings.init.wrapPayload && TableSettings.init.payloadSyntax);
}
