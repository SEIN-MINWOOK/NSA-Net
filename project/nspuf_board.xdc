## nspuf_board.xdc - FPGA Starter Kit III (Libertron), XC7A75T-1FGG484C
## 핀 출처: FPGA Starter Kit III User Manual v1.3, 6. Pin List
## DIP SW1~8 은 1.5V 뱅크(LVCMOS15), 나머지는 3.3V(LVCMOS33)

## ---- Clock 100 MHz (OSC1)
set_property -dict {PACKAGE_PIN R4  IOSTANDARD LVCMOS33} [get_ports sys_clk]
create_clock -period 10.000 -name sys_clk [get_ports sys_clk]

## ---- Reset 스위치 SW23 (누르면 Low)
set_property -dict {PACKAGE_PIN U7  IOSTANDARD LVCMOS33} [get_ports sys_rstb]

## ---- USB-UART (FT230XS)  2026-11-10: 매뉴얼의 TXD/RXD 는 FT230X 기준 -> FPGA rxd=N13, txd=N14 (보드 테스트로 확정, 2026-11-10)
set_property -dict {PACKAGE_PIN N14 IOSTANDARD LVCMOS33} [get_ports uart_txd]
set_property -dict {PACKAGE_PIN N13 IOSTANDARD LVCMOS33} [get_ports uart_rxd]

## ---- DIP SW1..SW8 (Bank 35, VCCIO 1.5V -> LVCMOS15)
##      claim = sw[4:0] = {SW1, SW2, SW3, SW4, SW5}  : SW1 = MSB, SW5 = LSB (왼쪽부터 읽는 2진수)
##      sw[7:5] = SW6..SW8 (미사용)
set_property -dict {PACKAGE_PIN J4  IOSTANDARD LVCMOS15} [get_ports {sw[4]}]
set_property -dict {PACKAGE_PIN L3  IOSTANDARD LVCMOS15} [get_ports {sw[3]}]
set_property -dict {PACKAGE_PIN K3  IOSTANDARD LVCMOS15} [get_ports {sw[2]}]
set_property -dict {PACKAGE_PIN M2  IOSTANDARD LVCMOS15} [get_ports {sw[1]}]
set_property -dict {PACKAGE_PIN K6  IOSTANDARD LVCMOS15} [get_ports {sw[0]}]
set_property -dict {PACKAGE_PIN J6  IOSTANDARD LVCMOS15} [get_ports {sw[5]}]
set_property -dict {PACKAGE_PIN L5  IOSTANDARD LVCMOS15} [get_ports {sw[6]}]
set_property -dict {PACKAGE_PIN L4  IOSTANDARD LVCMOS15} [get_ports {sw[7]}]

## ---- Push 버튼 MID (SW19, PB3, 누르면 High)
set_property -dict {PACKAGE_PIN M21 IOSTANDARD LVCMOS33} [get_ports btn_start]

## ---- LED1..LED16 -> led[0..15]
set_property -dict {PACKAGE_PIN Y18  IOSTANDARD LVCMOS33} [get_ports {led[0]}]
set_property -dict {PACKAGE_PIN AA18 IOSTANDARD LVCMOS33} [get_ports {led[1]}]
set_property -dict {PACKAGE_PIN AB18 IOSTANDARD LVCMOS33} [get_ports {led[2]}]
set_property -dict {PACKAGE_PIN W19  IOSTANDARD LVCMOS33} [get_ports {led[3]}]
set_property -dict {PACKAGE_PIN Y19  IOSTANDARD LVCMOS33} [get_ports {led[4]}]
set_property -dict {PACKAGE_PIN AA19 IOSTANDARD LVCMOS33} [get_ports {led[5]}]
set_property -dict {PACKAGE_PIN W20  IOSTANDARD LVCMOS33} [get_ports {led[6]}]
set_property -dict {PACKAGE_PIN AA20 IOSTANDARD LVCMOS33} [get_ports {led[7]}]
set_property -dict {PACKAGE_PIN AB20 IOSTANDARD LVCMOS33} [get_ports {led[8]}]
set_property -dict {PACKAGE_PIN W21  IOSTANDARD LVCMOS33} [get_ports {led[9]}]
set_property -dict {PACKAGE_PIN Y21  IOSTANDARD LVCMOS33} [get_ports {led[10]}]
set_property -dict {PACKAGE_PIN AA21 IOSTANDARD LVCMOS33} [get_ports {led[11]}]
set_property -dict {PACKAGE_PIN AB21 IOSTANDARD LVCMOS33} [get_ports {led[12]}]
set_property -dict {PACKAGE_PIN W22  IOSTANDARD LVCMOS33} [get_ports {led[13]}]
set_property -dict {PACKAGE_PIN Y22  IOSTANDARD LVCMOS33} [get_ports {led[14]}]
set_property -dict {PACKAGE_PIN AB22 IOSTANDARD LVCMOS33} [get_ports {led[15]}]

## ---- Character LCD (DIS1): A0 = RS, A1 = R/W, EN, D0..D7
set_property -dict {PACKAGE_PIN AA1 IOSTANDARD LVCMOS33} [get_ports lcd_rs]
set_property -dict {PACKAGE_PIN AB1 IOSTANDARD LVCMOS33} [get_ports lcd_rw]
set_property -dict {PACKAGE_PIN V3  IOSTANDARD LVCMOS33} [get_ports lcd_en]
set_property -dict {PACKAGE_PIN AB3 IOSTANDARD LVCMOS33} [get_ports {lcd_d[0]}]
set_property -dict {PACKAGE_PIN AB2 IOSTANDARD LVCMOS33} [get_ports {lcd_d[1]}]
set_property -dict {PACKAGE_PIN Y3  IOSTANDARD LVCMOS33} [get_ports {lcd_d[2]}]
set_property -dict {PACKAGE_PIN AA3 IOSTANDARD LVCMOS33} [get_ports {lcd_d[3]}]
set_property -dict {PACKAGE_PIN AA5 IOSTANDARD LVCMOS33} [get_ports {lcd_d[4]}]
set_property -dict {PACKAGE_PIN AB5 IOSTANDARD LVCMOS33} [get_ports {lcd_d[5]}]
set_property -dict {PACKAGE_PIN Y4  IOSTANDARD LVCMOS33} [get_ports {lcd_d[6]}]
set_property -dict {PACKAGE_PIN AA4 IOSTANDARD LVCMOS33} [get_ports {lcd_d[7]}]

## ---- 비동기 입출력 (스위치/버튼/UART/LED/LCD) 은 타이밍 분석 제외
set_false_path -from [get_ports {sys_rstb uart_rxd btn_start sw[*]}]
set_false_path -to   [get_ports {uart_txd led[*] lcd_rs lcd_rw lcd_en lcd_d[*]}]

## ---- 구성 전압 (bitstream DRC)
set_property CFGBVS VCCO        [current_design]
set_property CONFIG_VOLTAGE 3.3 [current_design]
