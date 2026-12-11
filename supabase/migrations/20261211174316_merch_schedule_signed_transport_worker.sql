select cron.schedule('loxada-merch-v3-signed-transport','* * * * *','call loxada_link.run_peer_worker()');;
