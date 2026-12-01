-- neorv32_daq_xbus: XBUS peripheral at 0xF000_0000. 8x SPI master + CAN 2.0A/B controller.
--
-- Word  Byte   Name            Access  Function
--   0   0x00   CAN_STATUS      R       [0] RX_AVAIL [1] RX_FULL [2] TX_BUSY [3] TX_DONE
--                                      [4] ERR [5] IRQ [15:8] RX_COUNT
--   1   0x04   CAN_ID          R       FIFO head: identifier [28:0]
--   2   0x08   CAN_FLAGS       R       FIFO head: [5] IDE [4] RTR [3:0] DLC
--   3   0x0C   CAN_DATA_HI     R       FIFO head: data bytes 0-3
--   4   0x10   CAN_DATA_LO     R       FIFO head: data bytes 4-7
--   5   0x14   CAN_POP         W       any write pops FIFO head
--   6   0x18   CAN_ERR         R/W1C   sticky: [0] RX_ERR [1] RX_OVR [2] ARB_LOST [3] BIT_ERR
--                                      [4] ACK_ERR [5] TX_REJECT [6] SPI_REJECT [8] TX_DONE
--   7   0x1C   CAN_CTRL        R/W     [0] IRQ_RX_EN [1] IRQ_ERR_EN [2] IRQ_TX_EN [3] ACK_EN
--   8   0x20   SPI_BUSY (R: bit = selected channel busy) / SPI_TX0 (W) ... SPI_TX7 at word 15
--              One shared SPI bus (SCLK/MOSI/MISO), 8 chip selects. Mode/clock/width: SPI_CFG (word 30).
--              Write to word 8+n = start transfer with CS n (tx right-aligned). Write while busy -> CAN_ERR[6].
--   9   0x24   SPI_DONE        R       bit n = channel n transfer finished (cleared on start)
--  16   0x40   SPI_RX0 ... SPI_RX7 at word 23   R   last result per channel (right-aligned)
--  24   0x60   CAN_BAUD        R/W     [15:0] BRP [21:16] NTQ [29:24] TSEG1
--  25   0x64   CAN_TX_ID       R/W     [28:0]
--  26   0x68   CAN_TX_FLAGS    R/W     [5] IDE [4] RTR [3:0] DLC
--  27   0x6C   CAN_TX_DATA_HI  R/W     bytes 0-3
--  28   0x70   CAN_TX_DATA_LO  R/W     bytes 4-7
--  29   0x74   CAN_TX_CMD      W [0] START [1] ABORT, R [0] TX_BUSY
--  30   0x78   SPI_CFG         R/W     [0] CPOL [1] CPHA [2] CS_HOLD (selected CS stays low between
--                                      transfers) [13:8] NBITS 1..32 (0=32) [31:16] DIV (SCLK = clk/(2*(DIV+1)))
--                                      reset 0x00032003 = mode 3, 32 bit, 3 MHz @ 24 MHz. Write while busy -> err_o.
--  31   0x7C   CAN_RXE         R       [15:0] falling-edge count of CAN RX (debug). CAN_STATUS[16] = live RX level
--  34   0x88   HANDSHAKE       R/W
-- Unmapped word, write to read-only word, invalid CAN_BAUD, or CAN_BAUD while TX busy -> err_o.
-- IRQ is level: stays asserted until FIFO popped / sticky bits cleared.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity neorv32_daq_xbus is
  port (
    clk_i      : in  std_ulogic;
    rstn_i     : in  std_ulogic;
    adr_i      : in  std_ulogic_vector(31 downto 0);
    dat_i      : in  std_ulogic_vector(31 downto 0);
    sel_i      : in  std_ulogic_vector(3 downto 0);
    we_i       : in  std_ulogic;
    stb_i      : in  std_ulogic;
    cyc_i      : in  std_ulogic;
    dat_o      : out std_ulogic_vector(31 downto 0);
    ack_o      : out std_ulogic;
    err_o      : out std_ulogic;
    irq_o      : out std_ulogic;
    can_rxd_i  : in  std_logic;
    can_txd_o  : out std_logic;
    spi_miso_i : in  std_logic;
    spi_sclk_o : out std_logic;
    spi_mosi_o : out std_logic;
    spi_cs_n_o : out std_logic_vector(7 downto 0);
    handshake_o : out std_logic
  );
end entity;

architecture rtl of neorv32_daq_xbus is
  constant FIFO_DEPTH : natural := 4;
  type fifo_t is array (0 to FIFO_DEPTH-1) of std_logic_vector(98 downto 0);

  -- CAN receive
  signal can_valid, can_ackd, can_err : std_logic;
  signal can_id : std_logic_vector(28 downto 0);
  signal can_ide, can_rtr : std_logic;
  signal can_dlc : std_logic_vector(3 downto 0);
  signal can_data : std_logic_vector(63 downto 0);
  signal can_bit_start, can_sample, can_rx_bit : std_logic;
  signal rx_push : std_logic;

  -- CAN transmit
  signal tx_dom, tx_active, tx_busy : std_logic;
  signal tx_done_p, tx_arb_p, tx_bit_p, tx_ack_p : std_logic;
  signal tx_start, tx_abort : std_logic;
  signal tx_id    : std_logic_vector(28 downto 0);
  signal tx_ide, tx_rtr : std_logic;
  signal tx_dlc   : std_logic_vector(3 downto 0);
  signal tx_data  : std_logic_vector(63 downto 0);

  -- CAN config / status
  signal baud_brp   : unsigned(15 downto 0);
  signal baud_ntq   : unsigned(5 downto 0);
  signal baud_tseg1 : unsigned(5 downto 0);
  signal ctrl       : std_logic_vector(3 downto 0);
  signal err_reg    : std_logic_vector(8 downto 0);
  signal err_any    : std_logic;
  signal fifo       : fifo_t;
  signal wr_ptr, rd_ptr : unsigned(1 downto 0);
  signal count      : unsigned(2 downto 0);
  signal head       : std_logic_vector(98 downto 0);
  signal rx_avail   : std_logic;
  signal irq_i      : std_logic;
  signal rxe_cnt    : unsigned(15 downto 0);
  signal rxb_d      : std_logic;

  type spi_rx_t is array (0 to 7) of std_logic_vector(31 downto 0);
  signal spi_m_busy, spi_m_done, spi_m_cs, spi_start : std_logic;
  signal spi_m_rx, spi_m_tx : std_logic_vector(31 downto 0);
  signal spi_sel     : natural range 0 to 7;
  signal spi_cpol, spi_cpha, spi_hold : std_logic;
  signal spi_div     : unsigned(15 downto 0);
  signal spi_nbits, spi_nbits_eff : unsigned(5 downto 0);
  signal spi_rx_ch   : spi_rx_t;
  signal spi_done_ch : std_logic_vector(7 downto 0);
  signal handshake_word : std_ulogic_vector(31 downto 0);
  signal selected : std_logic;
  signal ack_r, err_r : std_logic;
  signal ack_en_i : std_logic;
begin
  handshake_o <= handshake_word(0);
  selected <= '1' when cyc_i = '1' and stb_i = '1'
              and adr_i(31 downto 16) = x"F000" else '0';

  ack_o <= std_ulogic(ack_r);
  err_o <= std_ulogic(err_r);

  ack_en_i <= ctrl(3) and not tx_active;
  rx_push <= can_valid and not tx_active;   -- own frames are not stored

  u_can_rx : entity work.can_rx
    port map (
      clk => clk_i, rst_n => rstn_i,
      brp => baud_brp, ntq => baud_ntq, tseg1 => baud_tseg1,
      ack_en => ack_en_i,
      sync_dis => tx_active,
      rx => can_rxd_i, ack_drive => can_ackd,
      frame_valid => can_valid, f_id => can_id,
      f_ide => can_ide, f_rtr => can_rtr,
      f_dlc => can_dlc, f_data => can_data,
      err_pulse => can_err,
      bit_start_o => can_bit_start, sample_o => can_sample, rx_bit_o => can_rx_bit);

  u_can_tx : entity work.can_tx
    port map (
      clk => clk_i, rst_n => rstn_i,
      bit_start => can_bit_start, sample_tick => can_sample, rx_bit => can_rx_bit,
      start => tx_start, abort => tx_abort,
      t_id => tx_id, t_ide => tx_ide, t_rtr => tx_rtr,
      t_dlc => tx_dlc, t_data => tx_data,
      tx_dom => tx_dom, tx_active => tx_active, busy => tx_busy,
      done_pulse => tx_done_p, arb_pulse => tx_arb_p,
      bit_pulse => tx_bit_p, ack_pulse => tx_ack_p);

  can_txd_o <= not (can_ackd or tx_dom);

  head     <= fifo(to_integer(rd_ptr));
  rx_avail <= '1' when count /= 0 else '0';
  err_any  <= err_reg(0) or err_reg(1) or err_reg(3) or err_reg(4) or err_reg(5);
  irq_i    <= (ctrl(0) and rx_avail) or (ctrl(1) and err_any) or (ctrl(2) and err_reg(8));
  irq_o    <= std_ulogic(irq_i);

  u_spi : entity work.spi_master
    generic map (W => 32)
    port map (
      clk => clk_i, rst_n => rstn_i,
      start => spi_start,
      cpol => spi_cpol, cpha => spi_cpha,
      div => spi_div, nbits => spi_nbits_eff,
      tx => spi_m_tx, rx => spi_m_rx,
      busy => spi_m_busy, done => spi_m_done,
      sclk => spi_sclk_o, cs_n => spi_m_cs,
      mosi => spi_mosi_o, miso => spi_miso_i);

  spi_nbits_eff <= to_unsigned(32, 6) when spi_nbits = 0 else spi_nbits;

  gen_cs : for i in 0 to 7 generate
    spi_cs_n_o(i) <= (spi_m_cs and not spi_hold) when spi_sel = i else '1';
  end generate;

  process (clk_i, rstn_i)
    variable w       : natural range 0 to 63;
    variable ch      : natural range 0 to 7;
    variable acc     : boolean;
    variable bad     : boolean;
    variable pop     : boolean;
    variable push    : boolean;
    variable v_ntq, v_ts : unsigned(5 downto 0);
  begin
    if rstn_i = '0' then
      dat_o <= (others => '0');
      ack_r <= '0';
      err_r <= '0';
      spi_start <= '0';
      spi_m_tx <= (others => '0');
      spi_sel <= 0;
      spi_cpol <= '1'; spi_cpha <= '1'; spi_hold <= '0';
      spi_div <= to_unsigned(3, 16); spi_nbits <= to_unsigned(32, 6);
      spi_rx_ch <= (others => (others => '0'));
      spi_done_ch <= (others => '0');
      handshake_word <= (others => '0');
      baud_brp <= to_unsigned(2, 16);
      baud_ntq <= to_unsigned(16, 6);
      baud_tseg1 <= to_unsigned(11, 6);
      ctrl <= "1000";
      err_reg <= (others => '0');
      tx_id <= (others => '0'); tx_ide <= '0'; tx_rtr <= '0';
      tx_dlc <= (others => '0'); tx_data <= (others => '0');
      tx_start <= '0'; tx_abort <= '0';
      fifo <= (others => (others => '0'));
      wr_ptr <= (others => '0'); rd_ptr <= (others => '0'); count <= (others => '0');
      rxe_cnt <= (others => '0'); rxb_d <= '1';
    elsif rising_edge(clk_i) then
      ack_r <= '0';
      err_r <= '0';
      dat_o <= (others => '0');
      spi_start <= '0';
      tx_start <= '0';
      tx_abort <= '0';

      -- one response per transaction: new access only if no response was sent last cycle
      acc := (selected = '1') and (ack_r = '0') and (err_r = '0');
      bad := false;
      pop := false;
      w   := to_integer(unsigned(adr_i(7 downto 2)));

      if acc then
        if adr_i(15 downto 8) /= x"00" then
          bad := true;
        elsif we_i = '1' then
          case w is
            when 5 =>
              pop := true;
            when 6 =>
              err_reg <= err_reg and not std_logic_vector(dat_i(8 downto 0));
            when 7 =>
              ctrl <= std_logic_vector(dat_i(3 downto 0));
            when 8 to 15 =>
              if spi_m_busy = '1' or spi_start = '1' then
                err_reg(6) <= '1';
              else
                ch := w - 8;
                spi_sel <= ch;
                spi_m_tx <= std_logic_vector(dat_i);
                spi_start <= '1';
                spi_done_ch(ch) <= '0';
              end if;
            when 24 =>
              v_ntq := unsigned(dat_i(21 downto 16));
              v_ts  := unsigned(dat_i(29 downto 24));
              if tx_busy = '0' and v_ntq >= 4 and v_ts >= 1 and
                 resize(v_ts, 7) + 2 <= resize(v_ntq, 7) then
                baud_brp   <= unsigned(dat_i(15 downto 0));
                baud_ntq   <= v_ntq;
                baud_tseg1 <= v_ts;
              else
                bad := true;
              end if;
            when 25 =>
              tx_id <= std_logic_vector(dat_i(28 downto 0));
            when 26 =>
              tx_ide <= dat_i(5); tx_rtr <= dat_i(4);
              tx_dlc <= std_logic_vector(dat_i(3 downto 0));
            when 27 =>
              tx_data(63 downto 32) <= std_logic_vector(dat_i);
            when 28 =>
              tx_data(31 downto 0) <= std_logic_vector(dat_i);
            when 29 =>
              if dat_i(0) = '1' then
                if tx_busy = '1' then
                  err_reg(5) <= '1';
                else
                  tx_start <= '1';
                end if;
              end if;
              if dat_i(1) = '1' then
                tx_abort <= '1';
              end if;
            when 30 =>
              if spi_m_busy = '1' or spi_start = '1' then
                bad := true;
              else
                spi_cpol  <= dat_i(0);
                spi_cpha  <= dat_i(1);
                spi_hold  <= dat_i(2);
                spi_nbits <= unsigned(dat_i(13 downto 8));
                spi_div   <= unsigned(dat_i(31 downto 16));
              end if;
            when 34 =>
              handshake_word <= dat_i;
            when others =>
              bad := true;
          end case;
        else
          case w is
            when 0 =>
              dat_o(0) <= std_ulogic(rx_avail);
              if count = FIFO_DEPTH then dat_o(1) <= '1'; end if;
              dat_o(2) <= std_ulogic(tx_busy);
              dat_o(3) <= std_ulogic(err_reg(8));
              dat_o(4) <= std_ulogic(err_any);
              dat_o(5) <= std_ulogic(irq_i);
              dat_o(10 downto 8) <= std_ulogic_vector(count);
              dat_o(16) <= std_ulogic(can_rx_bit);
            when 1 =>
              if count /= 0 then dat_o(28 downto 0) <= std_ulogic_vector(head(98 downto 70)); end if;
            when 2 =>
              if count /= 0 then
                dat_o(5) <= std_ulogic(head(69));
                dat_o(4) <= std_ulogic(head(68));
                dat_o(3 downto 0) <= std_ulogic_vector(head(67 downto 64));
              end if;
            when 3 =>
              if count /= 0 then dat_o <= std_ulogic_vector(head(63 downto 32)); end if;
            when 4 =>
              if count /= 0 then dat_o <= std_ulogic_vector(head(31 downto 0)); end if;
            when 5 | 10 to 15 =>
              null;
            when 6 =>
              dat_o(8 downto 0) <= std_ulogic_vector(err_reg);
            when 7 =>
              dat_o(3 downto 0) <= std_ulogic_vector(ctrl);
            when 8 =>
              dat_o(spi_sel) <= std_ulogic(spi_m_busy);
            when 9 =>
              dat_o(7 downto 0) <= std_ulogic_vector(spi_done_ch);
            when 16 to 23 =>
              ch := w - 16;
              dat_o <= std_ulogic_vector(spi_rx_ch(ch));
            when 24 =>
              dat_o(15 downto 0)  <= std_ulogic_vector(baud_brp);
              dat_o(21 downto 16) <= std_ulogic_vector(baud_ntq);
              dat_o(29 downto 24) <= std_ulogic_vector(baud_tseg1);
            when 25 =>
              dat_o(28 downto 0) <= std_ulogic_vector(tx_id);
            when 26 =>
              dat_o(5) <= std_ulogic(tx_ide);
              dat_o(4) <= std_ulogic(tx_rtr);
              dat_o(3 downto 0) <= std_ulogic_vector(tx_dlc);
            when 27 =>
              dat_o <= std_ulogic_vector(tx_data(63 downto 32));
            when 28 =>
              dat_o <= std_ulogic_vector(tx_data(31 downto 0));
            when 29 =>
              dat_o(0) <= std_ulogic(tx_busy);
            when 30 =>
              dat_o(0) <= std_ulogic(spi_cpol);
              dat_o(1) <= std_ulogic(spi_cpha);
              dat_o(2) <= std_ulogic(spi_hold);
              dat_o(13 downto 8) <= std_ulogic_vector(spi_nbits);
              dat_o(31 downto 16) <= std_ulogic_vector(spi_div);
            when 31 =>
              dat_o(15 downto 0) <= std_ulogic_vector(rxe_cnt);
            when 34 =>
              dat_o <= handshake_word;
            when others =>
              bad := true;
          end case;
        end if;

        if bad then
          err_r <= '1';
          dat_o <= (others => '0');
        else
          ack_r <= '1';
        end if;
      end if;

      if spi_m_done = '1' then
        spi_rx_ch(spi_sel) <= spi_m_rx;
        spi_done_ch(spi_sel) <= '1';
      end if;

      -- RX FIFO
      push := (rx_push = '1') and (count /= FIFO_DEPTH);
      if push then
        fifo(to_integer(wr_ptr)) <= can_id & can_ide & can_rtr & can_dlc & can_data;
        wr_ptr <= wr_ptr + 1;
      end if;
      if pop and count /= 0 then
        rd_ptr <= rd_ptr + 1;
        if not push then count <= count - 1; end if;
      elsif push then
        count <= count + 1;
      end if;

      -- sticky events (set wins over W1C clear above)
      if can_err = '1' then err_reg(0) <= '1'; end if;
      if rx_push = '1' and count = FIFO_DEPTH then err_reg(1) <= '1'; end if;
      if tx_arb_p = '1'  then err_reg(2) <= '1'; end if;
      if tx_bit_p = '1'  then err_reg(3) <= '1'; end if;
      if tx_ack_p = '1'  then err_reg(4) <= '1'; end if;
      if tx_done_p = '1' then err_reg(8) <= '1'; end if;

      -- CAN RX debug: falling-edge counter on synchronized bus level
      rxb_d <= can_rx_bit;
      if rxb_d = '1' and can_rx_bit = '0' then rxe_cnt <= rxe_cnt + 1; end if;
    end if;
  end process;
end architecture;