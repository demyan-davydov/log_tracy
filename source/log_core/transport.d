//! Transport: where the bytes of a stream (UART, TCP) come from, for a StreamSource.
module log_core.transport;

import log_core.byte_source : ByteSource;

//! @brief Where the bytes of a stream come from: a connection that may drop and be tried
//! again. It reconnects by itself; the source only reads. Called from the thread of the
//! source, link() and stop() from any thread.
interface Transport
{
    //! Waits for bytes and takes up to buffer.length of them. While the connection is gone and
    //! being tried again it goes on waiting (link() tells it).
    //! @return how many bytes, more than 0; 0 only when the transport is closed for good: no byte
    //! will come, whether it was stopped or its connection can't be had again
    size_t read(ubyte[] buffer);

    //! The connection now
    ByteSource.Link link() const nothrow @nogc;

    //! Makes a read that waits return 0, and every one after it. Idempotent. It must break
    //! every wait of the transport: a connection being made, a connection being tried again,
    //! a read of a port. close() of the source waits for the thread of the transport, and the
    //! interface that calls it must not hang (a resolver that can't be interrupted is the one
    //! exception, to be written in the transport). It doesn't release the handle of the port or the
    //! socket while a read waits on it: the transport does that itself once its read has
    //! returned 0
    void stop() nothrow;
}
