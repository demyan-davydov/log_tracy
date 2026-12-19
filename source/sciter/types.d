//! The types and constants of Sciter's C API, for the code of the program: the handles
//! (HELEMENT, HWINDOW), the parameters and codes of the events, the keys, the flags and options
//! of Sciter. They are declared by the C API (the package sciter-capi); the program takes them
//! from here, so that only the wrapper (sciter.*) imports sciter.capi.*, and the program names what it takes
//! of them in its imports.
module sciter.types;

public import sciter.capi.behavior;
public import sciter.capi.def;
public import sciter.capi.key_codes;
public import sciter.capi.types;
public import sciter.capi.value : SCITER_VALUE;
