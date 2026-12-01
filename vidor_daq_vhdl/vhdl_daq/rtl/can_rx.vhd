-- can_rx: CAN 2.0A/B receiver. Std + ext frames, destuffing, CRC-15,
-- optional ACK. Bit timing: ntq TQ/bit, sample at end of TQ index tseg1.
-- 500 kbps @ 24 MHz: brp=2, ntq=16, tseg1=11 (sample point 75 %).
-- 1 Mbps   @ 24 MHz: brp=1, ntq=12, tseg1=8.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity can_rx is
  port (
    clk         : in  std_logic;
    rst_n       : in  std_logic;
    brp         : in  unsigned(15 downto 0);   -- clk cycles per TQ, minus 1
    ntq         : in  unsigned(5 downto 0);    -- TQ per bit
    tseg1       : in  unsigned(5 downto 0);    -- sample at end of this TQ index
    ack_en      : in  std_logic;
    sync_dis    : in  std_logic;               -- 1 = ignore edges (own TX active)
    rx          : in  std_logic;
    ack_drive   : out std_logic;               -- 1 = drive dominant
    frame_valid : out std_logic;
    f_id        : out std_logic_vector(28 downto 0);
    f_ide       : out std_logic;
    f_rtr       : out std_logic;
    f_dlc       : out std_logic_vector(3 downto 0);
    f_data      : out std_logic_vector(63 downto 0);  -- byte0 at (63 downto 56)
    err_pulse   : out std_logic;
    bit_start_o : out std_logic;               -- timing ticks shared with can_tx
    sample_o    : out std_logic;
    rx_bit_o    : out std_logic
  );
end entity;

architecture rtl of can_rx is
  type state_t is (s_idle, s_ida, s_rtrsrr, s_ide, s_idb, s_rtrb, s_r1, s_r0,
                   s_dlc, s_data, s_crc, s_crcdel, s_ack, s_ackdel, s_eof, s_err);
  constant POLY : std_logic_vector(14 downto 0) := "100010110011001";  -- 0x4599

  signal rx_m, rx_s, rx_d : std_logic;
  signal edge_fall        : std_logic;
  signal tqcnt            : unsigned(15 downto 0);
  signal bitq             : unsigned(5 downto 0);
  signal tq_tick, sample_tick, bit_start : std_logic;

  signal st       : state_t;
  signal cnt      : unsigned(6 downto 0);
  signal nbits    : unsigned(6 downto 0);
  signal run      : unsigned(2 downto 0);
  signal lastb    : std_logic;
  signal rtr_srr, ide_r, rtr_r, crc_ok : std_logic;
  signal crc      : std_logic_vector(14 downto 0);
  signal id_sh    : std_logic_vector(28 downto 0);
  signal dlc_r    : std_logic_vector(3 downto 0);
  signal data_sh  : std_logic_vector(63 downto 0);
  signal ack_i    : std_logic;
begin
  ack_drive <= ack_i;

  -- input sync + edge
  process (clk, rst_n)
  begin
    if rst_n = '0' then
      rx_m <= '1'; rx_s <= '1'; rx_d <= '1';
    elsif rising_edge(clk) then
      rx_m <= rx; rx_s <= rx_m; rx_d <= rx_s;
    end if;
  end process;
  edge_fall <= rx_d and not rx_s and not sync_dis;
  bit_start_o <= bit_start;
  sample_o    <= sample_tick;
  rx_bit_o    <= rx_s;

  -- bit timing (hard sync on every recessive->dominant edge)
  tq_tick     <= '1' when tqcnt >= brp else '0';
  sample_tick <= '1' when tq_tick = '1' and bitq = tseg1 and edge_fall = '0' else '0';
  bit_start   <= '1' when tq_tick = '1' and bitq = ntq - 1 and edge_fall = '0' else '0';

  process (clk, rst_n)
  begin
    if rst_n = '0' then
      tqcnt <= (others => '0'); bitq <= (others => '0');
    elsif rising_edge(clk) then
      if edge_fall = '1' then
        tqcnt <= (others => '0'); bitq <= (others => '0');
      elsif tq_tick = '1' then
        tqcnt <= (others => '0');
        if bitq = ntq - 1 then bitq <= (others => '0');
        else bitq <= bitq + 1;
        end if;
      else
        tqcnt <= tqcnt + 1;
      end if;
    end if;
  end process;

  -- frame parser
  process (clk, rst_n)
    variable b        : std_logic;
    variable crc_in   : std_logic;
    variable crc_nx   : std_logic_vector(14 downto 0);
    variable dlc_n    : std_logic_vector(3 downto 0);
    variable nbytes   : unsigned(3 downto 0);
    variable in_reg   : boolean;
    variable stuff    : boolean;
  begin
    if rst_n = '0' then
      st <= s_err; cnt <= (others => '0'); nbits <= (others => '0');
      run <= (others => '0'); lastb <= '1';
      rtr_srr <= '0'; ide_r <= '0'; rtr_r <= '0'; crc_ok <= '0';
      crc <= (others => '0'); id_sh <= (others => '0');
      dlc_r <= (others => '0'); data_sh <= (others => '0');
      ack_i <= '0'; frame_valid <= '0'; err_pulse <= '0';
      f_id <= (others => '0'); f_ide <= '0'; f_rtr <= '0';
      f_dlc <= (others => '0'); f_data <= (others => '0');
    elsif rising_edge(clk) then
      frame_valid <= '0';
      err_pulse   <= '0';

      if bit_start = '1' then
        if st = s_ack and crc_ok = '1' and ack_en = '1' then ack_i <= '1';
        else ack_i <= '0';
        end if;
      end if;

      if sample_tick = '1' then
        b      := rx_s;
        in_reg := (st >= s_ida) and (st <= s_crc);
        stuff  := (in_reg or st = s_crcdel) and run = 5;
        crc_in := b xor crc(14);
        crc_nx := crc(13 downto 0) & '0';
        if crc_in = '1' then crc_nx := crc_nx xor POLY; end if;
        dlc_n  := dlc_r(2 downto 0) & b;
        if unsigned(dlc_n) > 8 then nbytes := to_unsigned(8, 4);
        else nbytes := unsigned(dlc_n);
        end if;

        if st = s_idle then
          if b = '0' then
            st <= s_ida; cnt <= (others => '0'); run <= to_unsigned(1, 3);
            lastb <= '0'; crc <= (others => '0');
            id_sh <= (others => '0'); data_sh <= (others => '0');
          end if;

        elsif st = s_err then
          if b = '1' then
            if cnt = 10 then st <= s_idle;
            else cnt <= cnt + 1;
            end if;
          else
            cnt <= (others => '0');
          end if;

        elsif stuff then
          if b = lastb then
            st <= s_err; cnt <= (others => '0'); err_pulse <= '1';
          else
            lastb <= b; run <= to_unsigned(1, 3);
          end if;

        else
          if in_reg then
            if b = lastb then run <= run + 1;
            else run <= to_unsigned(1, 3); lastb <= b;
            end if;
            crc <= crc_nx;
          end if;

          case st is
            when s_ida =>
              id_sh <= id_sh(27 downto 0) & b;
              if cnt = 10 then st <= s_rtrsrr; else cnt <= cnt + 1; end if;

            when s_rtrsrr =>
              rtr_srr <= b; st <= s_ide;

            when s_ide =>
              ide_r <= b;
              if b = '1' then
                cnt <= (others => '0'); st <= s_idb;
              else
                rtr_r <= rtr_srr; st <= s_r0;
              end if;

            when s_idb =>
              id_sh <= id_sh(27 downto 0) & b;
              if cnt = 17 then st <= s_rtrb; else cnt <= cnt + 1; end if;

            when s_rtrb =>
              rtr_r <= b; st <= s_r1;

            when s_r1 =>
              st <= s_r0;

            when s_r0 =>
              cnt <= (others => '0'); st <= s_dlc;

            when s_dlc =>
              dlc_r <= dlc_n;
              if cnt = 3 then
                cnt <= (others => '0');
                if rtr_r = '1' or unsigned(dlc_n) = 0 then
                  nbits <= (others => '0'); st <= s_crc;
                else
                  nbits <= shift_left(resize(nbytes, 7), 3); st <= s_data;
                end if;
              else
                cnt <= cnt + 1;
              end if;

            when s_data =>
              data_sh <= data_sh(62 downto 0) & b;
              if cnt = nbits - 1 then
                cnt <= (others => '0'); st <= s_crc;
              else
                cnt <= cnt + 1;
              end if;

            when s_crc =>
              if cnt = 14 then st <= s_crcdel; else cnt <= cnt + 1; end if;

            when s_crcdel =>
              if crc = "000000000000000" and b = '1' then crc_ok <= '1';
              else crc_ok <= '0';
              end if;
              st <= s_ack;

            when s_ack =>
              st <= s_ackdel;

            when s_ackdel =>
              cnt <= (others => '0'); st <= s_eof;
              if crc_ok = '1' then
                frame_valid <= '1';
                f_id   <= id_sh;
                f_ide  <= ide_r;
                f_rtr  <= rtr_r;
                f_dlc  <= dlc_r;
                f_data <= std_logic_vector(
                            shift_left(unsigned(data_sh), 64 - to_integer(nbits)));
              end if;

            when s_eof =>
              if b = '0' then
                st <= s_err; cnt <= (others => '0'); err_pulse <= '1';
              elsif cnt = 6 then
                st <= s_idle;
              else
                cnt <= cnt + 1;
              end if;

            when others =>
              st <= s_err;
          end case;
        end if;
      end if;
    end if;
  end process;
end architecture;