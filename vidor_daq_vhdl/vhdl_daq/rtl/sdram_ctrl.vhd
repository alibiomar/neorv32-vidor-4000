--   __   __     __  __     __         __
--  /\ "-.\ \   /\ \/\ \   /\ \       /\ \
--  \ \ \-.  \  \ \ \_\ \  \ \ \____  \ \ \____
--   \ \_\\"\_\  \ \_____\  \ \_____\  \ \_____\
--    \/_/ \/_/   \/_____/   \/_____/   \/_____/
--   ______     ______       __     ______     ______     ______
--  /\  __ \   /\  == \     /\ \   /\  ___\   /\  ___\   /\__  _\
--  \ \ \/\ \  \ \  __<    _\_\ \  \ \  __\   \ \ \____  \/_/\ \/
--   \ \_____\  \ \_____\ /\_____\  \ \_____\  \ \_____\    \ \_\
--    \/_____/   \/_____/ \/_____/   \/_____/   \/_____/     \/_/
--
-- https://joshbassett.info
-- https://twitter.com/nullobject
-- https://github.com/nullobject
--
-- Copyright (c) 2020 Josh Bassett
--
-- Permission is hereby granted, free of charge, to any person obtaining a copy
-- of this software and associated documentation files (the "Software"), to deal
-- in the Software without restriction, including without limitation the rights
-- to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
-- copies of the Software, and to permit persons to whom the Software is
-- furnished to do so, subject to the following conditions:
--
-- The above copyright notice and this permission notice shall be included in all
-- copies or substantial portions of the Software.
--
-- THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
-- IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
-- FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
-- AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
-- LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
-- OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
-- SOFTWARE.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use ieee.math_real.all;

-- Adapted from nullobject/sdram-fpga (MIT) for the MKR Vidor 4000 SDRAM
-- (4M x 16, 12 row / 8 col / 2 bank bits).
-- Changes vs upstream:
--   * all address constants are width-generic (12-bit SDRAM address bus)
--   * byte-enable input (be) drives DQML/DQMH on write beats
--   * write data mux no longer indexes out of range after the burst
--   * default generics = Vidor geometry
entity sdram_ctrl is
  generic (
    CLK_FREQ : real;                      -- MHz

    ADDR_WIDTH : natural := 21;           -- 32-bit word address
    DATA_WIDTH : natural := 32;

    SDRAM_ADDR_WIDTH : natural := 12;
    SDRAM_DATA_WIDTH : natural := 16;
    SDRAM_COL_WIDTH  : natural := 8;
    SDRAM_ROW_WIDTH  : natural := 12;
    SDRAM_BANK_WIDTH : natural := 2;

    CAS_LATENCY  : natural := 2;
    BURST_LENGTH : natural := 2;

    T_DESL : real := 200000.0;
    T_MRD  : real :=     12.0;
    T_RC   : real :=     60.0;
    T_RCD  : real :=     18.0;
    T_RP   : real :=     18.0;
    T_WR   : real :=     12.0;
    T_REFI : real :=   7800.0
  );
  port (
    reset : in std_logic := '0';
    clk   : in std_logic;

    addr  : in unsigned(ADDR_WIDTH-1 downto 0);
    data  : in std_logic_vector(DATA_WIDTH-1 downto 0);
    be    : in std_logic_vector(3 downto 0) := "1111";
    we    : in std_logic;
    req   : in std_logic;
    ack   : out std_logic;
    valid : out std_logic;
    q     : out std_logic_vector(DATA_WIDTH-1 downto 0);

    sdram_a     : out unsigned(SDRAM_ADDR_WIDTH-1 downto 0);
    sdram_ba    : out unsigned(SDRAM_BANK_WIDTH-1 downto 0);
    sdram_dq    : inout std_logic_vector(SDRAM_DATA_WIDTH-1 downto 0);
    sdram_cke   : out std_logic;
    sdram_cs_n  : out std_logic;
    sdram_ras_n : out std_logic;
    sdram_cas_n : out std_logic;
    sdram_we_n  : out std_logic;
    sdram_dqml  : out std_logic;
    sdram_dqmh  : out std_logic
  );
end sdram_ctrl;

architecture arch of sdram_ctrl is
  function ilog2(n : natural) return natural is
  begin
    return natural(ceil(log2(real(n))));
  end ilog2;

  subtype command_t is std_logic_vector(3 downto 0);

  constant CMD_DESELECT     : command_t := "1---";
  constant CMD_LOAD_MODE    : command_t := "0000";
  constant CMD_AUTO_REFRESH : command_t := "0001";
  constant CMD_PRECHARGE    : command_t := "0010";
  constant CMD_ACTIVE       : command_t := "0011";
  constant CMD_WRITE        : command_t := "0100";
  constant CMD_READ         : command_t := "0101";
  constant CMD_STOP         : command_t := "0110";
  constant CMD_NOP          : command_t := "0111";

  constant BURST_TYPE       : natural := 0; -- 0=sequential
  constant WRITE_BURST_MODE : natural := 0; -- 0=burst, 1=single

  -- mode register: A9=WBM, A6:4=CAS, A3=BT, A2:0=burst length
  constant MODE_VAL : natural := WRITE_BURST_MODE*512 + CAS_LATENCY*16 + BURST_TYPE*8 + ilog2(BURST_LENGTH);
  constant MODE_REG : unsigned(SDRAM_ADDR_WIDTH-1 downto 0) := to_unsigned(MODE_VAL, SDRAM_ADDR_WIDTH);

  -- A10 = 1 (precharge all / auto precharge)
  constant A10_SET : unsigned(SDRAM_ADDR_WIDTH-1 downto 0) := (10 => '1', others => '0');

  constant CLK_PERIOD : real := 1.0/CLK_FREQ*1000.0;

  constant INIT_WAIT      : natural := natural(ceil(T_DESL/CLK_PERIOD));
  constant LOAD_MODE_WAIT : natural := natural(ceil(T_MRD/CLK_PERIOD));
  constant ACTIVE_WAIT    : natural := natural(ceil(T_RCD/CLK_PERIOD));
  constant REFRESH_WAIT   : natural := natural(ceil(T_RC/CLK_PERIOD));
  constant PRECHARGE_WAIT : natural := natural(ceil(T_RP/CLK_PERIOD));
  constant READ_WAIT      : natural := CAS_LATENCY+BURST_LENGTH;
  constant WRITE_WAIT     : natural := BURST_LENGTH+natural(ceil((T_WR+T_RP)/CLK_PERIOD));
  constant REFRESH_INTERVAL : natural := natural(floor(T_REFI/CLK_PERIOD))-10;

  type state_t is (INIT, MODE, IDLE, ACTIVE, READ, WRITE, REFRESH);

  signal state, next_state : state_t;
  signal cmd, next_cmd : command_t := CMD_NOP;

  signal start          : std_logic;
  signal load_mode_done : std_logic;
  signal active_done    : std_logic;
  signal refresh_done   : std_logic;
  signal first_word     : std_logic;
  signal read_done      : std_logic;
  signal write_done     : std_logic;
  signal should_refresh : std_logic;

  signal wait_counter    : natural range 0 to 65535;
  signal refresh_counter : natural range 0 to 1023;

  signal addr_reg : unsigned(SDRAM_COL_WIDTH+SDRAM_ROW_WIDTH+SDRAM_BANK_WIDTH-1 downto 0);
  signal data_reg : std_logic_vector(DATA_WIDTH-1 downto 0);
  signal be_reg   : std_logic_vector(3 downto 0);
  signal we_reg   : std_logic;
  signal q_reg    : std_logic_vector(DATA_WIDTH-1 downto 0);

  signal col_a : unsigned(SDRAM_ADDR_WIDTH-1 downto 0);

  alias col  : unsigned(SDRAM_COL_WIDTH-1 downto 0) is addr_reg(SDRAM_COL_WIDTH-1 downto 0);
  alias row  : unsigned(SDRAM_ROW_WIDTH-1 downto 0) is addr_reg(SDRAM_COL_WIDTH+SDRAM_ROW_WIDTH-1 downto SDRAM_COL_WIDTH);
  alias bank : unsigned(SDRAM_BANK_WIDTH-1 downto 0) is addr_reg(SDRAM_COL_WIDTH+SDRAM_ROW_WIDTH+SDRAM_BANK_WIDTH-1 downto SDRAM_COL_WIDTH+SDRAM_ROW_WIDTH);
begin
  fsm : process (state, wait_counter, req, we_reg, load_mode_done, active_done, refresh_done, read_done, write_done, should_refresh)
  begin
    next_state <= state;
    next_cmd <= CMD_NOP;

    case state is
      when INIT =>
        if wait_counter = 0 then
          next_cmd <= CMD_DESELECT;
        elsif wait_counter = INIT_WAIT-1 then
          next_cmd <= CMD_PRECHARGE;
        elsif wait_counter = INIT_WAIT+PRECHARGE_WAIT-1 then
          next_cmd <= CMD_AUTO_REFRESH;
        elsif wait_counter = INIT_WAIT+PRECHARGE_WAIT+REFRESH_WAIT-1 then
          next_cmd <= CMD_AUTO_REFRESH;
        elsif wait_counter = INIT_WAIT+PRECHARGE_WAIT+REFRESH_WAIT+REFRESH_WAIT-1 then
          next_state <= MODE;
          next_cmd   <= CMD_LOAD_MODE;
        end if;

      when MODE =>
        if load_mode_done = '1' then
          next_state <= IDLE;
        end if;

      when IDLE =>
        if should_refresh = '1' then
          next_state <= REFRESH;
          next_cmd   <= CMD_AUTO_REFRESH;
        elsif req = '1' then
          next_state <= ACTIVE;
          next_cmd   <= CMD_ACTIVE;
        end if;

      when ACTIVE =>
        if active_done = '1' then
          if we_reg = '1' then
            next_state <= WRITE;
            next_cmd   <= CMD_WRITE;
          else
            next_state <= READ;
            next_cmd   <= CMD_READ;
          end if;
        end if;

      when READ =>
        if read_done = '1' then
          if should_refresh = '1' then
            next_state <= REFRESH;
            next_cmd   <= CMD_AUTO_REFRESH;
          elsif req = '1' then
            next_state <= ACTIVE;
            next_cmd   <= CMD_ACTIVE;
          else
            next_state <= IDLE;
          end if;
        end if;

      when WRITE =>
        if write_done = '1' then
          if should_refresh = '1' then
            next_state <= REFRESH;
            next_cmd   <= CMD_AUTO_REFRESH;
          elsif req = '1' then
            next_state <= ACTIVE;
            next_cmd   <= CMD_ACTIVE;
          else
            next_state <= IDLE;
          end if;
        end if;

      when REFRESH =>
        if refresh_done = '1' then
          if req = '1' then
            next_state <= ACTIVE;
            next_cmd   <= CMD_ACTIVE;
          else
            next_state <= IDLE;
          end if;
        end if;
    end case;
  end process;

  latch_next_state : process (clk, reset)
  begin
    if reset = '1' then
      state <= INIT;
      cmd   <= CMD_NOP;
    elsif rising_edge(clk) then
      state <= next_state;
      cmd   <= next_cmd;
    end if;
  end process;

  update_wait_counter : process (clk, reset)
  begin
    if reset = '1' then
      wait_counter <= 0;
    elsif rising_edge(clk) then
      if state /= next_state then
        wait_counter <= 0;
      else
        wait_counter <= wait_counter + 1;
      end if;
    end if;
  end process;

  update_refresh_counter : process (clk, reset)
  begin
    if reset = '1' then
      refresh_counter <= 0;
    elsif rising_edge(clk) then
      if state = REFRESH and wait_counter = 0 then
        refresh_counter <= 0;
      elsif refresh_counter < 1023 then
        refresh_counter <= refresh_counter + 1;
      end if;
    end if;
  end process;

  latch_request : process (clk)
  begin
    if rising_edge(clk) then
      if start = '1' then
        addr_reg <= shift_left(resize(addr, addr_reg'length), 1);
        data_reg <= data;
        be_reg   <= be;
        we_reg   <= we;
      end if;
    end if;
  end process;

  latch_sdram_data : process (clk)
  begin
    if rising_edge(clk) then
      valid <= '0';
      if state = READ then
        if first_word = '1' then
          q_reg(31 downto 16) <= sdram_dq;
        elsif read_done = '1' then
          q_reg(15 downto 0) <= sdram_dq;
          valid <= '1';
        end if;
      end if;
    end if;
  end process;

  load_mode_done <= '1' when wait_counter = LOAD_MODE_WAIT-1 else '0';
  active_done    <= '1' when wait_counter = ACTIVE_WAIT-1    else '0';
  refresh_done   <= '1' when wait_counter = REFRESH_WAIT-1   else '0';
  first_word     <= '1' when wait_counter = CAS_LATENCY      else '0';
  read_done      <= '1' when wait_counter = READ_WAIT-1      else '0';
  write_done     <= '1' when wait_counter = WRITE_WAIT-1     else '0';

  should_refresh <= '1' when refresh_counter >= REFRESH_INTERVAL-1 else '0';

  start <= '1' when (state = IDLE) or
                    (state = READ and read_done = '1') or
                    (state = WRITE and write_done = '1') or
                    (state = REFRESH and refresh_done = '1') else '0';

  ack <= '1' when state = ACTIVE and wait_counter = 0 else '0';

  q <= q_reg;

  sdram_cke <= '0' when state = INIT and wait_counter = 0 else '1';

  (sdram_cs_n, sdram_ras_n, sdram_cas_n, sdram_we_n) <= cmd;

  with state select
    sdram_ba <=
      bank            when ACTIVE,
      bank            when READ,
      bank            when WRITE,
      (others => '0') when others;

  col_a <= A10_SET or resize(col, SDRAM_ADDR_WIDTH);

  with state select
    sdram_a <=
      A10_SET         when INIT,
      MODE_REG        when MODE,
      resize(row, SDRAM_ADDR_WIDTH) when ACTIVE,
      col_a           when READ,
      col_a           when WRITE,
      (others => '0') when others;

  -- write data / byte mask: beat 0 = upper half-word, beat 1 = lower half-word
  sdram_dq <= data_reg(31 downto 16) when state = WRITE and wait_counter = 0 else
              data_reg(15 downto 0)  when state = WRITE and wait_counter = 1 else
              (others => 'Z');

  sdram_dqmh <= not be_reg(3) when state = WRITE and wait_counter = 0 else
                not be_reg(1) when state = WRITE and wait_counter = 1 else
                '0';
  sdram_dqml <= not be_reg(2) when state = WRITE and wait_counter = 0 else
                not be_reg(0) when state = WRITE and wait_counter = 1 else
                '0';
end architecture arch;
