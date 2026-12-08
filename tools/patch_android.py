import re
p = 'android/app/src/main/AndroidManifest.xml'
s = open(p, encoding='utf-8').read()
if 'com.ryanheise.audioservice.AudioService' not in s:
    if 'xmlns:tools' not in s:
        s = s.replace('<manifest ', '<manifest xmlns:tools="http://schemas.android.com/tools" ', 1)
    perms = '''
    <uses-permission android:name="android.permission.INTERNET"/>
    <uses-permission android:name="android.permission.READ_MEDIA_AUDIO"/>
    <uses-permission android:name="android.permission.READ_EXTERNAL_STORAGE" android:maxSdkVersion="32"/>
    <uses-permission android:name="android.permission.FOREGROUND_SERVICE"/>
    <uses-permission android:name="android.permission.FOREGROUND_SERVICE_MEDIA_PLAYBACK"/>
    <uses-permission android:name="android.permission.WAKE_LOCK"/>
    <uses-permission android:name="android.permission.POST_NOTIFICATIONS"/>
'''
    s = re.sub(r'(<manifest[^>]*>)', lambda m: m.group(1) + perms, s, count=1)
    s = re.sub(r'android:label="[^"]*"', 'android:label="Aplayer"', s, count=1)
    comps = '''
        <service android:name="com.ryanheise.audioservice.AudioService"
            android:foregroundServiceType="mediaPlayback"
            android:exported="true" tools:ignore="Instantiatable">
            <intent-filter>
                <action android:name="android.media.browse.MediaBrowserService"/>
            </intent-filter>
        </service>
        <receiver android:name="com.ryanheise.audioservice.MediaButtonReceiver"
            android:exported="true" tools:ignore="Instantiatable">
            <intent-filter>
                <action android:name="android.intent.action.MEDIA_BUTTON"/>
            </intent-filter>
        </receiver>
    '''
    s = s.replace('</application>', comps + '</application>', 1)
    open(p, 'w', encoding='utf-8').write(s)

# Receive shared YouTube/audio URLs and hand them to Flutter.
s = open(p, encoding='utf-8').read()
if 'android.intent.action.SEND' not in s:
    marker = '<activity'
    start = s.find(marker)
    if start >= 0:
        close = s.find('</activity>', start)
        if close >= 0:
            filt = '''            <intent-filter>
                <action android:name="android.intent.action.SEND" />
                <category android:name="android.intent.category.DEFAULT" />
                <data android:mimeType="text/plain" />
            </intent-filter>
'''
            s = s[:close] + filt + s[close:]
            open(p, 'w', encoding='utf-8').write(s)
