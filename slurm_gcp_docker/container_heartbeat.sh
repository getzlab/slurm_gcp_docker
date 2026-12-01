#!/bin/bash

# runs inside each worker container, checks every 5 minutes if the container is
# healthy. if not, blacklist this node.

export CLOUDSDK_CONFIG=/slurm_gcloud_config

# add exponential backoff to all gcloud commands
shopt -s expand_aliases
alias gcloud=gcloud_exp_backoff

# create instance logfile
export LOGFILE=/mnt/nfs/clust_logs/${HOSTNAME}.heartbeat.log
[ -f $LOGFILE ] && rm -f $LOGFILE
exec > $LOGFILE 2>&1

# get zone of instance
ZONE=$(basename $(curl -H "Metadata-Flavor: Google" http://metadata.google.internal/computeMetadata/v1/instance/zone 2> /dev/null))

# run separate daemon to detect hung disks
/sgcpd/slurm_gcp_docker/hung_disk_daemon.py &

# run separate daemon to automatically resize boot disk
/sgcpd/slurm_gcp_docker/worker_boot_disk_resize.sh &

# For the controller check at the end of the loop: the Slurm configuration on the
# NFS share, the copy of it on this node's own disk that the check uses, and how
# many checks in a row the controller may miss before this node deletes itself.
SHARE_SLURM_CONF=$SLURM_CONF
HEARTBEAT_SLURM_CONF=/var/spool/slurm/heartbeat_slurm.conf
CONTROLLER_MISSES=0
CONTROLLER_MISSES_MAX=3

PODMAN_SLOW=0
while true; do
	# check if Podman is responsive. Under heavy disk I/O, starting podman alone
	# can take minutes on a node that's working (2026-11-14; see the disk queue
	# depth in worker_startup_script.sh), so the node is failed only after two
	# checks in a row time out
	if ! timeout 300 podman info &> /dev/null; then
		PODMAN_SLOW=$(( PODMAN_SLOW + 1 ))
		echo "`date` podman unresponsive for 300 s ($PODMAN_SLOW in a row)"
		if [ $PODMAN_SLOW -ge 2 ]; then
			echo "`date` podman flatlined"
			scontrol update nodename=$HOSTNAME state=FAIL reason="podman flatlined" && \
			gcloud compute instances delete $HOSTNAME --zone $ZONE --quiet
		fi
	else
		PODMAN_SLOW=0
	fi

	# check if disk is full (<5% space remaining on root partition)
	if ! df / | awk 'NR == 2 { if($4/($4 + $3) < 0.05) { exit 1 } }'; then
		echo "`date` local disk full"
		scontrol update nodename=$HOSTNAME state=FAIL reason="local disk full" && \
		gcloud compute instances delete $HOSTNAME --zone $ZONE --quiet
	fi

	# check if this node had problems attaching a disk (as reported by a task's
	# localization script)
	if [ -f /.fatal_disk_issue_sentinel ]; then
		echo "`date` fatal disk issue"
		scontrol update nodename=$HOSTNAME state=FAIL reason="disk attach problems" && \
		gcloud compute instances delete $HOSTNAME --zone $ZONE --quiet
	fi

	# check if controller is responding; self-destruct if not.
	#
	# The check must not depend on the NFS share. scontrol reads the Slurm
	# configuration, which is on the share, and on a hard mount that read blocks
	# for as long as the share is slow. So the check timed out with slurmctld
	# answering in milliseconds, and one timeout was enough: when two dozen
	# workflows began writing to the share together, every node whose check fell
	# in those minutes deleted itself with eight tasks running (2026-12-01: 26 of
	# about 70 nodes on one controller, and the same on four others). Slurm
	# requeued the tasks, since nothing tells it of a node that deletes itself
	# but SlurmdTimeout.
	#
	# The ping therefore uses the copy of the configuration on this node's own
	# disk, which leaves it a network call to slurmctld and nothing else. The
	# copy is refreshed when the share answers in time, and kept when it does
	# not. With no copy yet, nothing can be said about the controller.
	#
	# And one miss is not enough: the node deletes itself once the controller has
	# not answered CONTROLLER_MISSES_MAX checks in a row, about a minute apart. A
	# node that outlives a controller that is really gone by those minutes costs
	# far less than a node deleted under its tasks.
	timeout 10 cp -f "$SHARE_SLURM_CONF" "$HEARTBEAT_SLURM_CONF.new" 2> /dev/null && \
	  mv -f "$HEARTBEAT_SLURM_CONF.new" "$HEARTBEAT_SLURM_CONF"
	if [ -f "$HEARTBEAT_SLURM_CONF" ]; then
		# every scontrol call of this script, from here on
		export SLURM_CONF=$HEARTBEAT_SLURM_CONF
		timeout 30 bash -c 'scontrol ping | grep -q "is DOWN"'
		RC=$?
	else
		RC=1
	fi
	if [[ $RC == 124 || $RC == 0 ]]; then # 124 -> timeout; 0 -> grep succeeded
		CONTROLLER_MISSES=$(( CONTROLLER_MISSES + 1 ))
		# the log is on the share too, so a line may not get written
		timeout 1 bash -c "echo \"`date` controller $([ $RC == 124 ] && echo "did not answer in 30 s" || echo "is DOWN") ($CONTROLLER_MISSES in a row)\""
		if [ $CONTROLLER_MISSES -ge $CONTROLLER_MISSES_MAX ]; then
			timeout 1 bash -c "echo \"`date` self-destructing due to nonresponsive controller\""
			gcloud compute instances delete $HOSTNAME --zone $ZONE --quiet
		fi
		# look again soon, not after the full interval
		sleep 60
		continue
	fi
	CONTROLLER_MISSES=0

	sleep 300
done
