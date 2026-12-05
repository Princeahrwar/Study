// hello.c: a tiny module with a function worth breaking in
#include <linux/module.h>
#include <linux/init.h>
static int slots = 4;
module_param(slots, int, 0444);
static noinline int hello_per_slot(int total) { return total / slots; }
static int __init hello_init(void)
{
	pr_info("hello: per slot %d\n", hello_per_slot(1000));
	return 0;
}
static void __exit hello_exit(void) { }
module_init(hello_init);
module_exit(hello_exit);
MODULE_LICENSE("GPL");
