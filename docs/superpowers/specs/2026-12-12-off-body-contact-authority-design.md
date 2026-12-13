# Off-body contact must stop recording

The user confirms H10 was removed around 17:50 on December 12. Build 169 still recorded during 18:03–19:03 and displayed off-body alongside GOOD and running ECG/ACC. This is physical evidence against the old assumption that plausible HR/RR proves wear despite negative contact.

## Approach
Fresh explicit negative contact takes priority over numeric HR/RR plausibility. Reject measurements immediately and invalidate buffered/in-flight metric work; pause ECG/ACC after the existing five-second sustained-contact dwell. Keep the lightweight HR link for automatic resume. Negative contact cannot resume or forward beats during standby. Positive contact resumes; unsupported contact retains the existing consecutive plausible-frame resume gate. Unknown or expired contact alone must not cause standby, and motionless on-body recording remains allowed.

Preserving the old plausibility override reproduces the observed bug. Disconnecting the entire link risks reconnect loops and background resume, so retain pause-in-place. The tradeoff is intentional: explicitly poor contact pauses recording even if numeric beats look human; those numbers cannot establish a trustworthy body measurement. Do not silently delete or reinterpret historical data.

This follows the user's existing explicit no-recording-off-body requirement and ongoing fix/release authorization. Implementation choices are ours; no additional permission is needed.

Reference: Bluetooth HRS 1.0, section 3.1.1.1.2, defines false contact as absent or poor skin contact: https://www.bluetooth.com/wp-content/uploads/Files/Specification/HTML/HRS_v1.0/out/en/index-en.html
