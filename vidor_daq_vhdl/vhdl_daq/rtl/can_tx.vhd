-- can_tx: CAN 2.0A/B transmitter. Shares bit timing with can_rx.
-- Frame is latched on 'start'. Waits for bus idle (11 recessive bits),
-- sends SOF..EOF with stuffing + CRC-15, checks arbitration, bit and ACK.
--   arbitration lost -> releases bus, retries automatically when bus idle
--   bit error / ACK error -> releases bus, aborts, reports pulse
-- No error frames are generated.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity can_tx is
  port (
    clk         : in  std_logic;
    rst_n       : in  std_logic;
    bit_start   : in  std_logic;   -- from can_rx
    sample_tick : in  std_logic;   -- from can_rx
    rx_bit      : in  std_logic;   -- synchronized bus level, 1 = recessive
    start       : in  std_logic;   -- pulse: latch frame, begin
    abort       : in  std_logic;   -- pulse: cancel (only while waiting for bus)
    t_id        : in  std_logic_vector(28 downto 0);
    t_ide       : in  std_logic;
    t_rtr       : in  std_logic;
    t_dlc       : in  std_logic_vector(3 downto 0);
    t_data      : in  std_logic_vector(63 downto 0);  -- byte0 at (63 downto 56)
    tx_dom      : out std_logic;   -- 1 = drive dominant
    tx_active   : out std_logic;   -- 1 = this node is transmitting
    busy        : out std_logic;
    done_pulse  : out std_logic;
    arb_pulse   : out std_logic;
    bit_pulse   : out std_logic;
    ack_pulse   : out std_logic
  );
end entity;

architecture rtl of can_tx is
  type state_t is (s_idle, s_wait, s_body, s_crc, s_tail);
  constant POLY : std_logic_vector(14 downto 0) := "100010110011001";  -- 0x4599
  constant Z25  : std_logic_vector(24 downto 0) := (others => '0');
  constant Z45  : std_logic_vector(44 downto 0) := (others => '0');
begin
  process (clk, rst_n)
    variable st       : state_t;
    variable orig_sh  : std_logic_vector(127 downto 0);
    variable orig_n   : unsigned(7 downto 0);
    variable orig_arb : unsigned(7 downto 0);
    variable sh       : std_logic_vector(127 downto 0);
    variable rem_c    : unsigned(7 downto 0);
    variable fcnt     : unsigned(7 downto 0);
    variable crc      : std_logic_vector(14 downto 0);
    variable run      : unsigned(2 downto 0);
    variable lastb    : std_logic;
    variable tcnt     : unsigned(3 downto 0);
    variable idle_cnt : unsigned(3 downto 0);
    variable cur_bit, cur_arb, cur_ack, cur_last, cur_valid : std_logic;
    variable txb      : std_logic;
    variable go       : boolean;
    variable crc_in   : std_logic;
    variable nbytes   : unsigned(3 downto 0);
  begin
    if rst_n = '0' then
      st := s_idle;
      orig_sh := (others => '0'); orig_n := (others => '0'); orig_arb := (others => '0');
      sh := (others => '0'); rem_c := (others => '0'); fcnt := (others => '0');
      crc := (others => '0'); run := (others => '0'); lastb := '1';
      tcnt := (others => '0'); idle_cnt := (others => '0');
      cur_bit := '1'; cur_arb := '0'; cur_ack := '0'; cur_last := '0'; cur_valid := '0';
      tx_dom <= '0'; tx_active <= '0'; busy <= '0';
      done_pulse <= '0'; arb_pulse <= '0'; bit_pulse <= '0'; ack_pulse <= '0';
    elsif rising_edge(clk) then
      done_pulse <= '0'; arb_pulse <= '0'; bit_pulse <= '0'; ack_pulse <= '0';

      -- accept new frame
      if start = '1' and st = s_idle then
        nbytes := unsigned(t_dlc);
        if nbytes > 8 then nbytes := to_unsigned(8, 4); end if;
        if t_ide = '1' then
          orig_sh  := '0' & t_id(28 downto 18) & '1' & '1' & t_id(17 downto 0)
                      & t_rtr & '0' & '0' & t_dlc & t_data & Z25;
          orig_n   := to_unsigned(39, 8);
          orig_arb := to_unsigned(32, 8);
        else
          orig_sh  := '0' & t_id(10 downto 0) & t_rtr & '0' & '0' & t_dlc
                      & t_data & Z45;
          orig_n   := to_unsigned(19, 8);
          orig_arb := to_unsigned(13, 8);
        end if;
        if t_rtr = '0' then
          orig_n := orig_n + shift_left(resize(nbytes, 8), 3);
        end if;
        st := s_wait;
      end if;

      if abort = '1' and st = s_wait then
        st := s_idle;
      end if;

      -- bus idle detector: 11 consecutive recessive bits
      if sample_tick = '1' then
        if rx_bit = '1' then
          if idle_cnt /= 15 then idle_cnt := idle_cnt + 1; end if;
        else
          idle_cnt := (others => '0');
        end if;
      end if;

      -- monitor the bit sent in the previous bit time
      if sample_tick = '1' and cur_valid = '1' then
        cur_valid := '0';
        if cur_ack = '1' then
          if rx_bit = '1' then                       -- nobody ACKed
            ack_pulse <= '1';
            st := s_idle; tx_dom <= '0'; tx_active <= '0';
          end if;
        elsif rx_bit /= cur_bit then
          if cur_arb = '1' and cur_bit = '1' then    -- lost arbitration
            arb_pulse <= '1';
            st := s_wait; tx_dom <= '0'; tx_active <= '0';
          else                                       -- bit error
            bit_pulse <= '1';
            st := s_idle; tx_dom <= '0'; tx_active <= '0';
          end if;
        elsif cur_last = '1' then                    -- last EOF bit ok
          done_pulse <= '1';
          st := s_idle; tx_dom <= '0'; tx_active <= '0';
        end if;
      end if;

      -- drive next bit
      if bit_start = '1' then
        go := false;
        if st = s_wait then
          if idle_cnt >= 11 and rx_bit = '1' then
            sh := orig_sh; rem_c := orig_n; fcnt := (others => '0');
            crc := (others => '0'); run := (others => '0'); lastb := '1';
            st := s_body; tx_active <= '1';
            go := true;
          end if;
        elsif st /= s_idle then
          go := true;
        end if;

        if go then
          cur_arb := '0'; cur_ack := '0'; cur_last := '0';
          if (st = s_body or st = s_crc) and run = 5 then
            txb := not lastb; lastb := txb; run := to_unsigned(1, 3);   -- stuff bit
          elsif st = s_body then
            txb := sh(127); sh := sh(126 downto 0) & '0';
            crc_in := txb xor crc(14);
            crc := crc(13 downto 0) & '0';
            if crc_in = '1' then crc := crc xor POLY; end if;
            if fcnt >= 1 and fcnt <= orig_arb then cur_arb := '1'; end if;
            fcnt := fcnt + 1; rem_c := rem_c - 1;
            if txb = lastb then run := run + 1;
            else run := to_unsigned(1, 3); lastb := txb;
            end if;
            if rem_c = 0 then st := s_crc; rem_c := to_unsigned(15, 8); end if;
          elsif st = s_crc and rem_c /= 0 then
            txb := crc(14); crc := crc(13 downto 0) & '0'; rem_c := rem_c - 1;
            if txb = lastb then run := run + 1;
            else run := to_unsigned(1, 3); lastb := txb;
            end if;
          else                                       -- CRC del, ACK, ACK del, EOF
            if st = s_crc then st := s_tail; tcnt := (others => '0'); end if;
            txb := '1';
            if tcnt = 1 then cur_ack := '1'; end if;
            if tcnt = 9 then cur_last := '1'; end if;
            tcnt := tcnt + 1;
          end if;
          cur_bit := txb; cur_valid := '1';
          tx_dom <= not txb;
        end if;
      end if;

      if st = s_idle then busy <= '0'; else busy <= '1'; end if;
    end if;
  end process;
end architecture;