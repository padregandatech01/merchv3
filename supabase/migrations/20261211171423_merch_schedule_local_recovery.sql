create extension if not exists pg_cron;
select cron.schedule('loxada-merch-v3-local-recovery','*/5 * * * *','select loxada_merch.run_local_recovery()');;
