//! The address a picture of a file sent in a log is loaded by (`<img src>`):
//! `this://attachment/<document>/<generation>/<file>/<version>`. Built by the session in the list it
//! gives the script (the script never makes one), parsed by it when the window is asked for its bytes
//! (MainWindow.onLoadData). The generation of the document tells a file of the log opened anew apart
//! (its catalog numbers the files from 0 again); the version changes the address when the file changes
//! for the user (its state): Sciter keeps a picture by its address, and reads it again only for
//! another one. Sciter-free.
module ui.attachment_url;

//! The start of every such address
enum attachmentUrlScheme = "this://attachment/";

//! What an address names
struct AttachmentUrl
{
    int docId; // as the script knows the document
    uint generation; // of the document (DocumentStore.generation)
    size_t id; // of the file in the catalog of the document
}

//! The address of the file `id` of the document `docId` of `generation`, at `version_` (letters and
//! digits)
string attachmentUrl(int docId, uint generation, size_t id, string version_)
{
    import std.format : format;

    return format("%s%s/%s/%s/%s", attachmentUrlScheme, docId, generation, id, version_);
}

//! @returns false if `url` is no address of a file (another scheme, a part missing or not a number)
bool parseAttachmentUrl(string url, out AttachmentUrl named)
{
    import std.algorithm : findSplitBefore, skipOver;
    import std.array : split;
    import std.conv : ConvException, to;

    if (!url.skipOver(attachmentUrlScheme))
        return false;
    const parts = url.findSplitBefore("#")[0].findSplitBefore("?")[0].split("/");
    if (parts.length != 4 || parts[3].length == 0)
        return false;
    try
    {
        named = AttachmentUrl(parts[0].to!int, parts[1].to!uint, parts[2].to!size_t);
        return true;
    }
    catch (ConvException)
        return false;
}

@("attachmentUrl: the document, its generation, the file and its version; parsed back")
unittest
{
    const url = attachmentUrl(3, 2, 17, "complete");
    assert(url == "this://attachment/3/2/17/complete");
    AttachmentUrl named;
    assert(parseAttachmentUrl(url, named));
    assert(named == AttachmentUrl(3, 2, 17));
}

@("parseAttachmentUrl: another scheme, a part missing or no number is no address")
unittest
{
    AttachmentUrl named;
    assert(!parseAttachmentUrl("this://app/main.htm", named));
    assert(!parseAttachmentUrl("this://attachment/3/2/17", named), "no version");
    assert(!parseAttachmentUrl("this://attachment/3/x/17/complete", named));
    assert(!parseAttachmentUrl("this://attachment/3/2/-1/complete", named));
    assert(!parseAttachmentUrl("this://attachment/3/2/17/complete/more", named));
    assert(parseAttachmentUrl("this://attachment/3/2/17/complete?x#y", named), "a query or a fragment aside");
}
