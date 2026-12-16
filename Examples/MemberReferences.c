// A small fixture for testing field identity, access kinds and navigation.
typedef struct { unsigned words, letters, digitCount; } WordStats;
typedef struct { unsigned a, b, digitCount; } Other;

unsigned read_digits(const WordStats *s) { return s->digitCount; }
void increment_digits(WordStats *s) { s->digitCount++; }
void reset_digits(WordStats *s) { s->digitCount = 0; }
unsigned unrelated(const Other *o) { return o->digitCount; }

int main(void) {
    WordStats totals = {0};
    Other other = {0};
    reset_digits(&totals);
    increment_digits(&totals);
    return read_digits(&totals) != 1 || unrelated(&other);
}
