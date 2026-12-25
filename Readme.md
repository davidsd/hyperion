About 
-----

Hyperion is a Haskell framework for running concurrent computations on
an [HPC cluster](https://en.wikipedia.org/wiki/High-performance_computing) [1] [2], based
on the [distributed-process library](http://hackage.haskell.org/package/distributed-process-0.7.4). It is targeted at clusters running the [Slurm workload manager](https://slurm.schedmd.com/documentation.html). However, it can in principle be modified to use an arbitrary resource manager.

See the `example` directory for usage examples. The example `example/src-root-search/Main.hs` demonstrates most of the main features.

[1]: The design of Hyperion was heavily inspired by [Haxl](https://github.com/facebook/Haxl),
although unlike Haxl, we choose not to break the standard relationship between `ap` and `<*>`.

[2]: Hyperion is named after the (now defunct) Hyperion cluster at the [IAS](https://www.ias.edu/).

Author
------

David Simmons-Duffin (dsd AT caltech DOT edu) 2013-2019

Installation and Running
------------------------

- Run `stack build`

- Run an example computation: (TODO)
  
Programs that are started by name
---------------------------------

An executable can hold a list of programs. Each is a value: a name, a one-line
description, its settings, and a function that takes the settings.

```haskell
main :: IO ()
main = clusterProgramsMain config staticConfig installation
  [ clusterProgram "largest-root" "The largest root of a polynomial"
      MkRootSearch { coefficients = [-2, 0, 1], digits = 30 }
      searchRoot
  ]
```

- `master -p NAME` runs a program. `list` prints all of them, and `show NAME` the settings
  of one, with the code and the external programs that it would run with.
- Each run writes a record, `run-record.json`, into its data directory: the program with
  its settings, the reason given with `--reason`, the code, the site, the external programs,
  the database it continues from, its start, end, outcome and cost. A run that was killed
  has a record whose `end` is `null`.
- A program that cannot write its record at the start does not run. If the record cannot
  be completed at the end, that is only logged.
- How the executable knows its code is up to its build: see `Hyperion.RunRecord.recordedCode`.

Budget for Slurm jobs
---------------------

A master is started with `--core-hours NUMBER`: the budget for the
Slurm jobs it submits, in core-hours. The default is 0: a master
started without the option runs, and stops with the error
`BudgetExhausted` if it tries to submit a job.

- A job counts at its time limit from the moment it is to be submitted
  until Slurm's accounting says it has ended, and from then on at the
  time it ran. So the budget also limits how many jobs are out at once.
- A job that does not fit waits for the jobs that are out, and is
  submitted when they have left room for it. If none is out and it
  still does not fit, the master stops with the error
  `BudgetExhausted`. Nothing is cancelled.
- A job is counted as Slurm bills it: by the `billing` figure of the
  job in `sacct`, in units of what the job's partition bills for one
  CPU, times the time. That is the CPUs allocated to the job, or more
  where the cluster also bills for other resources (memory beyond a
  CPU's share). The partitions' weights are read once from
  `scontrol show partition`; a partition without weights bills 1 for a
  CPU. Before Slurm has the job, the CPUs it asks for stand in. Where Slurm allocates more than a job asks for
  (whole cores, whole nodes), the jobs let in by the smaller figure can
  together cost more than the budget, by at most the ratio of the two.
  The master then logs a warning, and further jobs wait as above.
- A master with a budget needs `sacct`: it asks it once before it
  submits anything, and every 30 seconds about the jobs that are out. While
  `sacct` gives no answer, no job counts as ended and launches wait.
- Every job is submitted with `--no-requeue`: Slurm does not put a
  job back in the queue by itself.
- The count is per program: a master that is started again, also on the
  database of an earlier one, starts from zero.

See `Hyperion.Slurm.Budget`.

A running job does not outlive its master
-----------------------------------------

A worker watches the node of its master. When the master ends, however
it ends (a reboot of its machine included), or the connection to it is
lost, the worker ends at once, and with it its Slurm job and whatever
the job was computing; the job is `FAILED` in Slurm's records. Only a
master whose machine goes down without closing its connections is
noticed late: after the kernel's TCP keep-alive time, about two hours
by default on Linux.

A job that is still in the queue when its master ends stays there.
When it starts, it tries to connect for 50 seconds and then ends.

External programs
-----------------

`Hyperion.Program` is the one way to start a program that is not part
of the Haskell code.

- A `Program` is what a site says about it: the absolute path of its
  executable, and the environment variables it needs. It is started
  with the environment of the job plus those variables; a variable
  named there replaces the job's. Nothing else is done before it runs:
  no script, no module is loaded. A program finds its libraries by the
  paths recorded in it when it was built.
- An `MpiLauncher` is the program that starts others on the tasks of a
  job (`srun`, `mpirun`), with its own fixed arguments and its options
  for a number of processes. `Processes` says how many it starts: one
  on every task (`OnePerTask`), a number on each node (`PerNode`), or
  one in all (`Single`). A site whose
  launcher sometimes fails to start the program gives it a
  `launchRetry`, which says how such a failure is told from one of the
  program, and how long to wait before each new try. A program that
  was started and failed is not run again. `srunLauncher` has one for
  Slurm's `srun`.
- `command` and `mpiCommand` make a `Command` from a program and its
  arguments, `mpiCommand` also from the number of processes. `run`, `runWritingTo` and `runReadingOutput` run one to its
  end, write to the log what is run and how long it took, and throw a
  `ProgramError` if it cannot be started or ends in failure.
- `findMissingPrograms` says which programs of a list cannot be started.
  Call it on the site's programs at the start of `main`, so that a
  wrong path is found before a job is submitted.

A worker that is lost
---------------------

A worker started inside a job, on a node the job holds, has five minutes to
connect (`Hyperion.Job.timeForJobWorkerToConnect`), and then the use of it ends
in a `WorkerConnectionTimeout`. A worker in a Slurm queue may take as long as
it needs. The time that a connected worker is used has no limit.

A worker that dies is noticed when its connection to its master closes. The
programs it has started do not hold that connection open.

Documentation
-------------

Documentation is available at
[https://davidsd.github.io/hyperion/](https://davidsd.github.io/hyperion/).
