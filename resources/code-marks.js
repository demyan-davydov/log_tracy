// What a token of JavaScript is marked as for its color (the code of a call in
// the MCP journal): a keyword, a literal, a string, a number, a comment, or
// nothing. Sciter's Tokenizer splits the text (platform.js markTokens); this
// decides the mark of each token, by its type and its text. Plain logic: the
// tests load it.

const KEYWORDS = new Set([
    "async", "await", "break", "case", "catch", "class", "const", "continue", "default", "delete", "do",
    "else", "export", "extends", "finally", "for", "function", "if", "import", "in", "instanceof", "let",
    "new", "of", "return", "static", "super", "switch", "throw", "try", "typeof", "var", "void", "while",
    "yield", "get", "set",
]);

const LITERALS = new Set(["true", "false", "null", "undefined", "this", "NaN", "Infinity"]);

// The marks of the types of tokens other than a name
const MARKS_OF_TYPES = { "string": "string", "number": "number", "number-unit": "number", "comment": "comment" };

// @param type - of the token, as Sciter's Tokenizer says it ("name", "string", "operator", ...)
// @param text - of the token
// @returns the name of its mark (`::mark(name)` in CSS), null for none
export function tokenMark(type, text) {
    if (type === "name") return KEYWORDS.has(text) ? "keyword" : LITERALS.has(text) ? "literal" : null;
    return MARKS_OF_TYPES[type] ?? null;
}
