import os, sys, pathlib
from typing import TextIO

a="Name: Reset lockout on success" + os.linesep + "Default: no" + os.linesep + "Priority: 0" + os.linesep + "Auth-Type: Additional Auth:" + os.linesep + "    required     pam_faillock.so authsucc"
b="Name: Reset lockout on success" + os.linesep + "Default: no" + os.linesep + "Priority: 0" + os.linesep + "Auth-Type: Additional Auth:" + os.linesep + "    required     pam_faillock.so authsucc"
c="Name: Notify on account lockout"+ os.linesep +"Default: no" "Priority: 1024"+ os.linesep + "Auth-Type: Additional Auth:"+ os.linesep + "    required    pam_faillock.so preauth"
#Create the 3 files
os.system('sudo touch /usr/share/pam-configs/faillock && sudo touch /usr/share/pam-configs/faillock_reset && sudo touch /usr/share/pam-configs/faillock_notify')

os.system('sudo nano /usr/share/pam-configs/faillock')
print(a)
sys.stdout: TextIO = open("/usr/share/pam-configs/faillock", "w")
sys.stdout.write()
os.system('sudo nano /usr/share/pam-configs/faillock_reset')
print(b)
os.system('sudo nano /usr/share/pam-configs/faillock_notify')
print(c)
os.system('sudo pam-auth-update')