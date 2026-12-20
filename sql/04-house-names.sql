-- 20 December 2026: the four houses get their final names.
-- Each name echoes a colour pair. The site adds the second colour itself.
-- Players keep their house: only the name and main colour change.
update public.houses set name = 'Scarletfire', colour = '#c8323a' where id = 1;  -- scarlet and gold
update public.houses set name = 'Cobaltquill', colour = '#2f5fb3' where id = 2;  -- blue and bronze
update public.houses set name = 'Jadevane',    colour = '#2e8b57' where id = 3;  -- emerald and silver
update public.houses set name = 'Ambergrove',  colour = '#e8c23a' where id = 4;  -- yellow and black
