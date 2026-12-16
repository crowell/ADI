// A small, self-contained Mach-O for exploring the views in ADI.
#include <ctype.h>
#include <stdio.h>
#include <string.h>

typedef struct {
    unsigned words;
    unsigned letters;
    unsigned digits;
} Counts;

static int is_letter(unsigned char c) {
    return (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z');
}

static int is_digit(unsigned char c) {
    return c >= '0' && c <= '9';
}

static void count_char(Counts *totals, unsigned char c) {
    if (is_digit(c)) totals->digits++;
    if (is_letter(c)) totals->letters++;
}

static int is_separator(unsigned char c) {
    return c == ' ' || c == '\n' || c == '\t';
}

static Counts count_words(const char *s) {
    Counts totals = {0};
    int in_word = 0;
    while (*s) {
        unsigned char c = *s++;
        count_char(&totals, c);
        if (is_separator(c)) {
            in_word = 0;
        } else if (!in_word) {
            in_word = 1;
            totals.words++;
        }
    }
    return totals;
}

static const char *plural(unsigned n) {
    return n == 1 ? "" : "s";
}

static void print_count(unsigned value, const char *label) {
    printf("%u %s%s\n", value, label, plural(value));
}

static void print_summary(Counts totals) {
    print_count(totals.words, "word");
    print_count(totals.letters, "letter");
    print_count(totals.digits, "digit");
}

static int show_help(void) {
    puts("Usage: WordCount [text]");
    return 0;
}

static int analyze_text(const char *text) {
    if (!*text) return 1;
    print_summary(count_words(text));
    return 0;
}

int main(int argc, char **argv) {
    if (argc < 2) return analyze_text("Hello from radare2");
    if (strcmp(argv[1], "--help") == 0) return show_help();
    return analyze_text(argv[1]);
}
