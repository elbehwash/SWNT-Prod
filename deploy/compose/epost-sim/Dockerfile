# Egypt Post simulator for the proof of concept: Python standard library only.
FROM python:3.12-alpine
WORKDIR /app
COPY sim.py seed.json ./
RUN adduser -D -u 10001 sim && mkdir /data && chown sim /data
USER 10001
EXPOSE 8070
CMD ["python", "-u", "sim.py"]
