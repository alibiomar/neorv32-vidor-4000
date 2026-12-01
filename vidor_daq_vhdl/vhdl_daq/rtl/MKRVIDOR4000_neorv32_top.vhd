library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

library neorv32;
use neorv32.neorv32_package.all;

entity MKRVIDOR4000_neorv32_top is
  port (
    iCLK       : in std_logic;
    iRESETn    : in std_logic;

    bMKR_AREF  : inout std_logic;
    bMKR_A     : inout std_logic_vector(6 downto 0);
    bMKR_D     : inout std_logic_vector(14 downto 0);

    bPEX_PIN12 : inout std_logic;
    bPEX_PIN14 : inout std_logic;
    bPEX_PIN16 : inout std_logic;
    bPEX_PIN20 : inout std_logic;
    bPEX_PIN28 : inout std_logic;
    bPEX_PIN30 : inout std_logic;
    bPEX_PIN32 : inout std_logic;
    bPEX_PIN42 : inout std_logic;
    bPEX_PIN44 : inout std_logic;
    bPEX_PIN45 : inout std_logic;
    bPEX_PIN46 : inout std_logic;
    bPEX_PIN47 : inout std_logic;
    bPEX_PIN48 : inout std_logic;
    bPEX_PIN49 : inout std_logic;

    -- SAMD / FPGA interrupt signals
    iSAM_INT   : out std_logic;
    oSAM_INT   : in std_logic;

    -- NINA interface
    bWM_PIO1   : inout std_logic;
    bWM_PIO7   : inout std_logic;
    bWM_PIO21  : inout std_logic;
    bWM_PIO27  : inout std_logic;
    bWM_PIO28  : inout std_logic;
    bWM_PIO29  : inout std_logic;
    bWM_PIO31  : inout std_logic;
    bWM_PIO35  : inout std_logic;
    bWM_PIO36  : inout std_logic;

    iWM_TX     : in std_logic;
    oWM_RX     : inout std_logic;
    oWM_RESET  : inout std_logic;

    -- on-board SDRAM (4M x 16)
    oSDRAM_CLK  : out   std_logic;
    oSDRAM_CKE  : out   std_logic;
    oSDRAM_CSn  : out   std_logic;
    oSDRAM_RASn : out   std_logic;
    oSDRAM_CASn : out   std_logic;
    oSDRAM_WEn  : out   std_logic;
    oSDRAM_BA   : out   std_logic_vector(1 downto 0);
    oSDRAM_ADDR : out   std_logic_vector(11 downto 0);
    oSDRAM_DQM  : out   std_logic_vector(1 downto 0);
    bSDRAM_DQ   : inout std_logic_vector(15 downto 0)
  );
end entity;

architecture rtl of MKRVIDOR4000_neorv32_top is

  component SYSTEM_PLL is
    port (
      areset : in std_logic;
      inclk0 : in std_logic;
      c0,c1,c2,c3,c4 : out std_logic;
      locked : out std_logic
    );
  end component;

  signal clk24, locked : std_logic;
  signal rstcnt : unsigned(7 downto 0);
  signal rstn : std_logic;

  signal xadr : std_ulogic_vector(31 downto 0);
  signal xdat_o, xdat_i : std_ulogic_vector(31 downto 0);
  signal xcyc, xstb, xwe, xack, xerr : std_ulogic;
  signal xsel : std_ulogic_vector(3 downto 0);

  signal can_rxd, can_txd : std_logic;
  signal neorv32_handshake : std_logic;

  signal raw_cnt : unsigned(23 downto 0) := (others => '0');

  signal spi_miso, spi_sclk, spi_mosi : std_logic;
  signal spi_cs_n : std_logic_vector(7 downto 0);

  signal cpu_uart_txd, cpu_uart_rxd : std_ulogic;
  signal daq_irq : std_ulogic;

  -- SDRAM
  signal clk_mem, clk_sdram : std_logic;
  signal sdr_a   : unsigned(11 downto 0);
  signal sdr_ba  : unsigned(1 downto 0);
  signal sdr_dat : std_ulogic_vector(31 downto 0);
  signal sdr_ack, sdr_err, sdr_ready : std_ulogic;
  signal daq_dat : std_ulogic_vector(31 downto 0);
  signal daq_ack, daq_err : std_ulogic;

begin

  --------------------------------------------------------------------
  -- PLL
  --------------------------------------------------------------------

  PLL_inst : SYSTEM_PLL
    port map (
      areset => '0',
      inclk0 => iCLK,
      c0 => clk24,
      c1 => open,
      c2 => clk_mem,
      c3 => clk_sdram,
      c4 => open,
      locked => locked
    );

  --------------------------------------------------------------------
  -- Reset generator
  --------------------------------------------------------------------

  process (clk24, locked)
  begin
    if locked = '0' then
      rstcnt <= (others => '0');
    elsif rising_edge(clk24) then
      if rstcnt(7) = '0' then
        rstcnt <= rstcnt + 1;
      end if;
    end if;
  end process;

  process (iCLK)
  begin
    if rising_edge(iCLK) then
      raw_cnt <= raw_cnt + 1;
    end if;
  end process;

  rstn <= rstcnt(7);

  --------------------------------------------------------------------
  -- NEORV32 CPU
  --------------------------------------------------------------------

  u_neorv32 : neorv32_top
    generic map (
      CLOCK_FREQUENCY => 24000000,
      BOOT_MODE_SELECT => 2,

      RISCV_ISA_C => true,
      RISCV_ISA_M => true,
      RISCV_ISA_Zicntr => true,

      IMEM_EN => true,
      IMEM_SIZE => 16*1024,
      IMEM_OUTREG_EN => false,

      DMEM_EN => true,
      DMEM_SIZE => 8*1024,

      IO_UART0_EN => true,
      IO_UART0_RX_FIFO => 64,
      IO_UART0_TX_FIFO => 64,

      IO_CLINT_EN => true,

      XBUS_EN => true,
      XBUS_TIMEOUT => 2048
    )
    port map (
      clk_i => std_ulogic(clk24),
      rstn_i => std_ulogic(rstn),

      uart0_txd_o => cpu_uart_txd,
      uart0_rxd_i => cpu_uart_rxd,

      xbus_adr_o => xadr,
      xbus_dat_o => xdat_o,
      xbus_cti_o => open,
      xbus_tag_o => open,
      xbus_we_o => xwe,
      xbus_sel_o => xsel,
      xbus_stb_o => xstb,
      xbus_cyc_o => xcyc,

      xbus_dat_i => xdat_i,
      xbus_ack_i => xack,
      xbus_err_i => xerr,

      irq_mei_i => daq_irq
    );

  --------------------------------------------------------------------
  -- DAQ XBUS peripheral
  --------------------------------------------------------------------

  u_daq : entity work.neorv32_daq_xbus
    port map (
      clk_i => std_ulogic(clk24),
      rstn_i => std_ulogic(rstn),

      adr_i => xadr,
      dat_i => xdat_o,
      sel_i => xsel,
      we_i => xwe,
      stb_i => xstb,
      cyc_i => xcyc,

      dat_o => daq_dat,
      ack_o => daq_ack,
      err_o => daq_err,

      irq_o => daq_irq,

      can_rxd_i => can_rxd,
      can_txd_o => can_txd,

      spi_miso_i => spi_miso,
      spi_sclk_o => spi_sclk,
      spi_mosi_o => spi_mosi,
      spi_cs_n_o => spi_cs_n,

      handshake_o => neorv32_handshake
    );

  --------------------------------------------------------------------
  -- SDRAM XBUS window 0xC0000000..0xC07FFFFF (8 MB)
  --------------------------------------------------------------------

  u_sdram : entity work.neorv32_sdram_xbus
    generic map (
      BASE        => x"C0000000",
      MEM_CLK_MHZ => 104.2
    )
    port map (
      clk_i     => std_ulogic(clk24),
      rstn_i    => std_ulogic(rstn),
      mem_clk_i => clk_mem,

      adr_i => xadr,
      dat_i => xdat_o,
      sel_i => xsel,
      we_i  => xwe,
      stb_i => xstb,
      cyc_i => xcyc,

      dat_o => sdr_dat,
      ack_o => sdr_ack,
      err_o => sdr_err,
      ready_o => sdr_ready,

      sdram_a     => sdr_a,
      sdram_ba    => sdr_ba,
      sdram_dq    => bSDRAM_DQ,
      sdram_cke   => oSDRAM_CKE,
      sdram_cs_n  => oSDRAM_CSn,
      sdram_ras_n => oSDRAM_RASn,
      sdram_cas_n => oSDRAM_CASn,
      sdram_we_n  => oSDRAM_WEn,
      sdram_dqml  => oSDRAM_DQM(0),
      sdram_dqmh  => oSDRAM_DQM(1)
    );

  oSDRAM_ADDR <= std_logic_vector(sdr_a);
  oSDRAM_BA   <= std_logic_vector(sdr_ba);
  oSDRAM_CLK  <= clk_sdram;

  -- response mux (each slave only responds inside its own window)
  xack   <= daq_ack or sdr_ack;
  xerr   <= daq_err or sdr_err;
  xdat_i <= sdr_dat when sdr_ack = '1' else daq_dat;

  --------------------------------------------------------------------
  -- DAQ SPI (D3=SCLK, D11=MOSI, D12=MISO,
  --          CS0..4 = A0..A4, CS5 = AREF, CS6 = D4, CS7 = D5)
  --------------------------------------------------------------------

  spi_miso <= bMKR_D(12);
  bMKR_D(12) <= 'Z';

  bMKR_D(3) <= spi_sclk;
  bMKR_D(11) <= spi_mosi;

  --------------------------------------------------------------------
  -- CAN (D1=TX, D2=RX)
  --------------------------------------------------------------------

  bMKR_D(1) <= can_txd;

  can_rxd <= bMKR_D(2);
  bMKR_D(2) <= 'Z';

  --------------------------------------------------------------------
  -- NEORV32 UART0 (D0=TX)
  --------------------------------------------------------------------

  bMKR_D(0) <= std_logic(cpu_uart_txd);
  cpu_uart_rxd <= '1';

  --------------------------------------------------------------------
  -- NINA bridge: SAMD21 SPI/control signals pass directly to nina-fw pins
  --------------------------------------------------------------------

  -- SAMD SPI and control pins: high-Z on FPGA side
  bMKR_D(8)  <= 'Z'; -- PA16 / MOSI
  bMKR_D(9)  <= 'Z'; -- PA17 / SCK
  bMKR_A(5)  <= 'Z'; -- RESET
  bMKR_A(6)  <= 'Z'; -- GPIO0

  -- NINA signals driven by NINA: high-Z on FPGA side
  bWM_PIO1  <= 'Z'; -- NINA GPIO23 / MISO
  bWM_PIO7  <= 'Z'; -- NINA pin 7 / ACK

  -- MISO and ACK: NINA -> SAMD
  bMKR_D(10) <= bWM_PIO1;
  iSAM_INT   <= bWM_PIO7;

  -- Reset and boot control: SAMD -> NINA
  oWM_RESET <= bMKR_A(5); -- NINA RESET_N
  bWM_PIO27 <= bMKR_A(6); -- NINA pin 27 / GPIO0

  -- MOSI, SCK, and SS are isolated while reset is asserted so GPIO12 stays
  -- low during the NINA flash boot sequence.
  bWM_PIO36 <= bMKR_D(8) when bMKR_A(5) = '1' else 'Z'; -- MOSI
  bWM_PIO29 <= bMKR_D(9) when bMKR_A(5) = '1' else 'Z'; -- SCK
  bWM_PIO28 <= oSAM_INT  when bMKR_A(5) = '1' else 'Z'; -- SS

  --------------------------------------------------------------------
  -- Unused NINA pins
  --------------------------------------------------------------------

  bWM_PIO21 <= 'Z';
  bWM_PIO31  <= 'Z';
  bWM_PIO35  <= 'Z';

  --------------------------------------------------------------------
  -- NINA UART
  --------------------------------------------------------------------

  bMKR_D(13) <= iWM_TX;

  oWM_RX <= bMKR_D(14);
  bMKR_D(14) <= 'Z';

  --------------------------------------------------------------------
  -- Heartbeat LED 
  --------------------------------------------------------------------

  bMKR_D(6) <=  'Z';
  bMKR_D(7) <= std_logic(raw_cnt(23));

  --------------------------------------------------------------------
  -- PEX unused
  --------------------------------------------------------------------

  bPEX_PIN12 <= 'Z';
  bPEX_PIN14 <= 'Z';
  bPEX_PIN16 <= 'Z';
  bPEX_PIN20 <= 'Z';
  bPEX_PIN28 <= 'Z';
  bPEX_PIN30 <= 'Z';
  bPEX_PIN32 <= 'Z';
  bPEX_PIN42 <= 'Z';
  bPEX_PIN44 <= 'Z';
  bPEX_PIN45 <= 'Z';
  bPEX_PIN46 <= 'Z';
  bPEX_PIN47 <= 'Z';
  bPEX_PIN48 <= 'Z';
  bPEX_PIN49 <= 'Z';

  --------------------------------------------------------------------
  -- DAQ chip-select outputs
  --------------------------------------------------------------------

  bMKR_A(0) <= spi_cs_n(0);
  bMKR_A(1) <= spi_cs_n(1);
  bMKR_A(2) <= spi_cs_n(2);
  bMKR_A(3) <= spi_cs_n(3);
  bMKR_A(4) <= spi_cs_n(4);

  bMKR_AREF <= spi_cs_n(5);

  bMKR_D(4) <= spi_cs_n(6);
  bMKR_D(5) <= spi_cs_n(7);

end architecture;