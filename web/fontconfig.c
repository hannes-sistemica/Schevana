#define _GNU_SOURCE
// fontconfig's calls, as Schevana makes them to find a family's file, over
// the fonts the page carries in /fonts: DejaVu's, whatever family is
// asked for, by its kind (monospace, serif, sans-serif) and its weight
// and slant.

#include <stdlib.h>
#include <string.h>
#include <strings.h>

typedef struct {
  char name[512];
  char file[128];
} Pattern;

void *FcConfigGetCurrent(void) {
  static int config;
  return &config;
}

int FcGetVersion(void) { return 21500; }

void *FcNameParse(const char *name) {
  Pattern *p = calloc(1, sizeof *p);
  strncpy(p->name, name, sizeof p->name - 1);
  return p;
}

int FcConfigSubstitute(void *config, void *pattern, int kind) { return 1; }

void FcDefaultSubstitute(void *pattern) {}

void FcPatternDestroy(void *pattern) { free(pattern); }

static int has(const char *s, const char *part) {
  return strcasestr(s, part) != NULL;
}

// The pattern is "families:slant=N:weight=N", as (schevana core fonts)
// writes it.
void *FcFontMatch(void *config, void *pattern, int *result) {
  const char *name = ((Pattern *)pattern)->name;
  Pattern *m = calloc(1, sizeof *m);
  const char *colon = strchr(name, ':');
  size_t n = colon ? (size_t)(colon - name) : strlen(name);
  char family[512];
  int bold = has(name, "weight=200") || has(name, "bold");
  int slanted = has(name, "slant=100") || has(name, "italic") ||
                has(name, "oblique");
  memcpy(family, name, n);
  family[n] = 0;
  if (has(family, "mono") || has(family, "courier") || has(family, "code"))
    strcpy(m->file, bold ? (slanted ? "/fonts/DejaVuSansMono-BoldOblique.ttf"
                                    : "/fonts/DejaVuSansMono-Bold.ttf")
                         : (slanted ? "/fonts/DejaVuSansMono-Oblique.ttf"
                                    : "/fonts/DejaVuSansMono.ttf"));
  else if (has(family, "serif") && !has(family, "sans"))
    strcpy(m->file, bold ? "/fonts/DejaVuSerif-Bold.ttf"
                         : "/fonts/DejaVuSerif.ttf");
  else
    strcpy(m->file, bold ? "/fonts/DejaVuSans-Bold.ttf"
                         : "/fonts/DejaVuSans.ttf");
  strcpy(m->name, family);
  if (result) *result = 0;
  return m;
}

int FcPatternGetString(void *pattern, const char *object, int n,
                       const char **out) {
  Pattern *p = pattern;
  if (n != 0) return 1;
  if (strcmp(object, "file") == 0) *out = p->file;
  else if (strcmp(object, "family") == 0) *out = p->name;
  else return 1;
  return 0;
}

int FcPatternGetInteger(void *pattern, const char *object, int n, int *out) {
  if (n != 0 || strcmp(object, "index") != 0) return 1;
  *out = 0;
  return 0;
}
