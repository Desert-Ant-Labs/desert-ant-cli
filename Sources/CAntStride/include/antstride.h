/* The C ABI of libantstride.a (macOS, Linux, Windows).
 *
 * Text goes in and comes out as UTF-8 JSON with an explicit length. The library reads no files, opens no
 * connections and starts no processes: it answers, and the caller acts. */
#ifndef ANTSTRIDE_H
#define ANTSTRIDE_H

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Goes up with every change a caller has to know about: a new function, event, action or required field. An
 * optional field leaves it as it is. A library works with every header from antstride_abi_oldest() to
 * antstride_abi_version(). */
#define ANTSTRIDE_ABI_VERSION 2

enum {
    ANTSTRIDE_OK = 0,
    ANTSTRIDE_BAD_INPUT = 1,     /* a null pointer, or text that isn't the JSON this call takes */
    ANTSTRIDE_UNKNOWN_EVENT = 2, /* an event or call this library has no answer for; the session stays usable */
    ANTSTRIDE_FAILED = 3         /* the library couldn't write its answer */
};

typedef struct antstride_session antstride_session;

int antstride_abi_version(void);
int antstride_abi_oldest(void);

/* JSON with the version, target, commit and compiler. Belongs to the library, so don't free it. */
const char *antstride_build_info(void);

/* Compares a text file before and after an edit. Any thread may call this.
 * request: {"path": "notes.md", "before": "...", "after": "..."}
 * answer:  {"problems": ["..."], "words": 120}, without "words" for a file that isn't prose */
int antstride_check_file(const char *request, size_t length, char **answer, size_t *answer_length);

/* Opens one session per turn or background check.
 * options: {"turn": {"config": {...}, "initialConvo": [...], "askBack": {...}}} or {"check": {"config": {...}}}
 * Calls on one session may come from any thread, one at a time. */
int antstride_session_open(const char *options, size_t length, antstride_session **session);

/* Reports an event to the session and returns the next action, both as JSON. */
int antstride_session_next(antstride_session *session, const char *event, size_t length, char **action, size_t *action_length);

/* Reads the post-turn state snapshot (convo, turnStartIndex, askBack, finalReply, token counts)
 * from a turn session as UTF-8 JSON. */
int antstride_session_state(antstride_session *session, char **state, size_t *state_length);

/* Closes and frees a session handle. NULL is fine. */
void antstride_session_close(antstride_session *session);

/* Stateless JSON call for harness prompt texts, short tool descriptions, folding budgets, compact read
 * payloads, and formatting helpers. request: {"<name>": {...}}, such as
 * {"inferModelTier": {"modelID": "...", "contextWindow": 32768}}. Any thread may call this. */
int antstride_call(const char *request, size_t length, char **answer, size_t *answer_length);

/* Frees an answer, state, or action string returned by the library. NULL is fine. */
void antstride_free(char *text);

#ifdef __cplusplus
}
#endif
#endif
