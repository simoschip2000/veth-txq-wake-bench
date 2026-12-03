// SPDX-License-Identifier: GPL-2.0
// The real clock of the CPU this runs on: a chain of dependent adds runs
// at one add per cycle, so adds per second are cycles per second. Run it
// pinned inside the bench-mode partition, e.g.
//   sudo ./bench-mode.sh run taskset -c 9 tools/cyc
#include <stdio.h>
#include <time.h>

int main(void)
{
	unsigned long n = 1000000000UL, x = 0, i;
	struct timespec a, b;
	double s;

	clock_gettime(CLOCK_MONOTONIC, &a);
	for (i = 0; i < n; i++)
		asm volatile("add $1, %0\n\tadd $1, %0\n\tadd $1, %0\n\tadd $1, %0\n\t"
			     "add $1, %0\n\tadd $1, %0\n\tadd $1, %0\n\tadd $1, %0" : "+r"(x));
	clock_gettime(CLOCK_MONOTONIC, &b);
	s = (b.tv_sec - a.tv_sec) + (b.tv_nsec - a.tv_nsec) / 1e9;
	printf("%.0f MHz (%lu dependent adds in %.3f s)\n", 8.0 * n / s / 1e6, 8 * n, s);
	return x == 0;
}
