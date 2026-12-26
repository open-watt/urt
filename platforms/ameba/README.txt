RTL8720 serial console
======================

Open port 0 at 115200 baud, 8 data bits, no parity and one stop bit.
It uses the boot console (LOGUART, hardware UART2). The boot pin selection
stays in effect, either PA16/PA17 or PA29/PA30. Other ports, pin changes,
flow control, RS-485 and DMA are unavailable through this driver.

The minimum receive threshold is four characters (about 347 us), even
for shorter rx_latency_us requests. It rises to eight when eight
characters fit in that time. A threshold interrupt leaves one
byte in the FIFO so an idle interrupt can mark the end of the burst.
Short bursts arrive on idle. The minimum gap is one character (10 bit times).
A one-bit timeout can split consecutive bytes at 115200 baud.
Use uart_rx_timing to read the selected threshold time and gap.
