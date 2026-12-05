/* fault.c: bare-metal Cortex-M3 program that faults, and a HardFault handler that hands the stacked frame to C */
#include <stdint.h>
#define SCB_CFSR  (*(volatile uint32_t *)0xE000ED28)   /* configurable fault status: MemManage, BusFault, UsageFault */
#define SCB_HFSR  (*(volatile uint32_t *)0xE000ED2C)   /* HardFault status: FORCED = escalated from another fault */
#define SCB_BFAR  (*(volatile uint32_t *)0xE000ED38)   /* bus fault address, valid if CFSR.BFARVALID */
struct frame { uint32_t r0, r1, r2, r3, r12, lr, pc, xpsr; };   /* pushed by hardware on exception entry */
volatile int mode = 1;                                            /* 1: bad load, 2: bad function pointer */
volatile uint32_t cfsr, hfsr, bfar;
extern uint32_t _stack_top, _sidata, _sdata, _edata, _sbss, _ebss;
void reset_handler(void);
void hardfault_handler(void);
__attribute__((section(".vectors"), used)) static const void *vectors[] = {
    &_stack_top, reset_handler, 0, hardfault_handler,          /* initial SP, reset, NMI, HardFault */
};
__attribute__((noinline)) void hardfault_c(struct frame *f) {
    cfsr = SCB_CFSR; hfsr = SCB_HFSR; bfar = SCB_BFAR;
    (void)f;
    for (;;) ;                                                    /* a debugger attaches here */
}
__attribute__((naked)) void hardfault_handler(void) {
    __asm volatile("tst lr, #4\n ite eq\n mrseq r0, msp\n mrsne r0, psp\n b hardfault_c\n");   /* which stack? */
}
__attribute__((noinline)) uint32_t read_sensor(volatile uint32_t *reg) { return *reg; }
__attribute__((noinline)) void call(void (*fn)(void)) { fn(); }
__attribute__((aligned(4))) static void tick(void) { }   /* aligned: see the QEMU note in the text */
void reset_handler(void) {
    for (uint32_t *s = &_sidata, *d = &_sdata; d < &_edata; ) *d++ = *s++;   /* startup: copy .data */
    for (uint32_t *d = &_sbss; d < &_ebss; ) *d++ = 0;                          /* and zero .bss */
    if (mode == 1) read_sensor((volatile uint32_t *)0x60000000);                 /* nothing is mapped there */
    else call((void (*)(void))((uint32_t)tick & ~1u));                           /* Thumb bit cleared */
    for (;;) ;
}
