#include <limits.h>
#include <stdio.h>
extern int probe_add(int, int);
int main(int argc, char **argv) { (void)argv; if (argc > 1) return probe_add(INT_MAX, 1); int n = probe_add(19,23); printf("%d\n",n); return n != 42; }
